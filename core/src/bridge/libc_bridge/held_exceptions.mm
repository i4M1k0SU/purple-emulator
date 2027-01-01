// Part of core/src/bridge/libc_bridge.mm: C++ exceptions held as an exception_ptr holds one: made, thrown again, and ended.

// A std::future_error for `code`, made as the guest's own throw makes one but
// not thrown: alive by the one reference its maker has, in exception_ptr_refs_.
uint32_t LibcBridge::holdFutureError(uint32_t code, Interpreter& interpreter, ObjCBridge& objc,
                                     std::string* err) {
    GuestMemory& memory = *heap_.memory();
    CpuState& cpu = interpreter.cpu();
    constexpr uint32_t kFutureErrorSize = 16;
    const uint32_t header = heap_.alloc(kCxaPrefixSize + kFutureErrorSize);
    if (!header) {
        if (err) *err = "no room in the guest heap for a std::future_error";
        return 0;
    }
    memset(memory.host(header), 0, kCxaPrefixSize + kFutureErrorSize);
    const uint32_t obj = header + kCxaPrefixSize;
    if (!call("__ZNSt3__115future_categoryEv", interpreter, objc, err)) return 0;
    cpu.r[2] = cpu.r[0];
    cpu.r[1] = code;
    cpu.r[0] = obj;
    if (!call("__ZNSt3__112future_errorC1ENS_10error_codeE", interpreter, objc, err)) return 0;
    memory.write<uint32_t>(header + kCxaExceptionType, objc.cxxRuntimeSymbol("__ZTINSt3__112future_errorE"));
    memory.write<uint32_t>(header + kCxaDestructor,
                           interpreter.loaderRef().trapForSymbol("__ZNSt3__112future_errorD1Ev"));
    exception_ptr_refs_[obj] = 1;
    return obj;
}

// The object thrown again, by a header of its own, as the real runtime's
// dependent exceptions have: each throw is caught and ended by itself, so that
// two threads may be in handlers of one object at once, and the caller's
// reference is the throw's until its handler ends. Without one the object was
// gone when what held it was unwound on the way to the handler.
bool LibcBridge::throwHeldException(uint32_t obj, Interpreter& interpreter, ObjCBridge& objc,
                                    std::string* err) {
    GuestMemory& memory = *heap_.memory();
    CpuState& cpu = interpreter.cpu();
    const uint32_t header = heap_.alloc(kCxaPrefixSize + 4);
    if (!header) {
        if (err) *err = "no room in the guest heap to throw an exception again";
        return false;
    }
    memset(memory.host(header), 0, kCxaPrefixSize + 4);
    memory.write<uint32_t>(header + kCxaPrimary, obj);
    cpu.r[0] = header + kCxaPrefixSize;
    cpu.r[1] = memory.read<uint32_t>(obj - kCxaPrefixSize + kCxaExceptionType);
    cpu.r[2] = 0;
    return call(kCxaThrowName, interpreter, objc, err);
}

// A reference the less. The last one out destroys an object no handler has,
// as the last handler out destroys one that no reference is left to.
bool LibcBridge::releaseException(uint32_t obj, ObjCBridge& objc, std::string* err) {
    GuestMemory& memory = *heap_.memory();
    const auto it = exception_ptr_refs_.find(obj);
    if (it == exception_ptr_refs_.end()) return true;
    if (--it->second) return true;
    exception_ptr_refs_.erase(it);
    const uint32_t exc = obj - kUnwindExcSize, header = obj - kCxaPrefixSize;
    if (obj < kCxaPrefixSize || memory.regionEnd(header) < uint64_t{header} + kCxaHeaderSize ||
        memory.read<uint32_t>(header + kCxaHandlerCount) != 0 ||
        std::find(caught_exceptions_.begin(), caught_exceptions_.end(), exc) != caught_exceptions_.end())
        return true;
    return endException(exc, objc, err);
}

// The last handler of the exception at `exc` has left it, or nobody is left to
// throw it again.
bool LibcBridge::endException(uint32_t exc, ObjCBridge& objc, std::string* err) {
    GuestMemory& memory = *heap_.memory();
    const uint32_t header = exc - kCxaHeaderSize, obj = exc + kUnwindExcSize;
    if (const uint32_t primary = memory.read<uint32_t>(header + kCxaPrimary)) {
        heap_.free(header);
        return releaseException(primary, objc, err);
    }
    if (exception_ptr_refs_.count(obj)) return true;
    if (const uint32_t dtor = memory.read<uint32_t>(header + kCxaDestructor)) {
        std::string why;
        if (!objc.callGuestPointer(dtor, {obj}, {}, nullptr, &why)) {
            if (err) *err = "guest exception destructor did not run: " + why;
            return false;
        }
    }
    heap_.free(header);
    return true;
}
