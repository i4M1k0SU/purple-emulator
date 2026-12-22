"""Objective-C 2.0 metadata reader for the 32-bit (ILP32) runtime layout.

Everything here assumes the armv7 struct layouts from objc-runtime-new.h with
__LP64__ undefined: no `reserved` word in class_ro_t, 4-byte pointers, 12-byte
method_t, 20-byte ivar_t.
"""

from __future__ import annotations

import struct
from dataclasses import dataclass, field

from .macho import MachO

RO_META = 1 << 0
RO_ROOT = 1 << 1

CLASS_T_SIZE = 20
CLASS_RO_T_SIZE = 40
METHOD_T_SIZE = 12
IVAR_T_SIZE = 20
CATEGORY_T_SIZE = 24


@dataclass
class Method:
    name: str
    types: str
    imp: int

    @property
    def is_thumb(self) -> bool:
        return bool(self.imp & 1)

    @property
    def addr(self) -> int:
        return self.imp & ~1


@dataclass
class Ivar:
    name: str
    type: str
    offset: int
    offset_addr: int
    size: int
    alignment: int


@dataclass
class ObjCClass:
    addr: int
    name: str
    superclass_addr: int
    superclass_name: str        # "" when unresolved
    superclass_external: bool
    instance_start: int
    instance_size: int
    flags: int
    methods: list[Method] = field(default_factory=list)
    class_methods: list[Method] = field(default_factory=list)
    ivars: list[Ivar] = field(default_factory=list)
    protocols: list[str] = field(default_factory=list)

    @property
    def is_root(self) -> bool:
        return bool(self.flags & RO_ROOT)


@dataclass
class ObjCCategory:
    addr: int
    name: str
    cls_name: str
    cls_external: bool
    methods: list[Method] = field(default_factory=list)
    class_methods: list[Method] = field(default_factory=list)


class ObjCImage:
    def __init__(self, mo: MachO):
        self.mo = mo
        # address -> bound symbol name, for pointers dyld fills in at load time
        self.bind_at: dict[int, str] = {
            b.address: b.symbol for b in mo.binds() if b.symbol
        }
        self.classes: list[ObjCClass] = []
        self.categories: list[ObjCCategory] = []
        self.selectors: list[str] = []
        self.external_classrefs: list[str] = []
        self.external_superrefs: list[str] = []
        self.nonlazy_classes: set[int] = set()
        # Entries in the class and category lists that do not point at one.
        # Empty for every well-formed image; see _parse_classes.
        self.unreadable_classes: list[str] = []

        self._parse_nonlazy()
        self._parse_classes()
        self._parse_categories()
        self._parse_selrefs()
        self._parse_classrefs()

    # ------------------------------------------------------------- helpers

    def _ptr_list(self, segname: str, sectname: str) -> list[int]:
        sec = self.mo.section(segname, sectname)
        if sec is None or sec.size == 0:
            return []
        raw = self.mo.section_data(sec)
        n = sec.size // 4
        return list(struct.unpack_from(f"<{n}I", raw, 0))

    def _method_list(self, addr: int) -> list[Method]:
        if addr == 0:
            return []
        entsize, count = struct.unpack("<2I", self.mo.read(addr, 8))
        entsize &= ~0xFFFF0000  # strip flags stored in the high bits
        if entsize == 0:
            entsize = METHOD_T_SIZE
        out: list[Method] = []
        for i in range(count):
            base = addr + 8 + i * entsize
            name_p, types_p, imp = struct.unpack("<3I", self.mo.read(base, 12))
            out.append(
                Method(self.mo.cstring(name_p), self.mo.cstring(types_p), imp)
            )
        return out

    def _ivar_list(self, addr: int) -> list[Ivar]:
        if addr == 0:
            return []
        entsize, count = struct.unpack("<2I", self.mo.read(addr, 8))
        if entsize == 0:
            entsize = IVAR_T_SIZE
        out: list[Ivar] = []
        for i in range(count):
            base = addr + 8 + i * entsize
            off_p, name_p, type_p, align, size = struct.unpack(
                "<5I", self.mo.read(base, 20)
            )
            offset = self.mo.u32(off_p) if off_p else 0
            out.append(
                Ivar(
                    self.mo.cstring(name_p),
                    self.mo.cstring(type_p),
                    offset,
                    off_p,
                    size,
                    align,
                )
            )
        return out

    def _protocol_list(self, addr: int) -> list[str]:
        if addr == 0:
            return []
        count = self.mo.u32(addr)
        out: list[str] = []
        for i in range(count):
            proto = self.mo.u32(addr + 4 + i * 4)
            if proto:
                # protocol_t: isa, name, ...
                out.append(self.mo.cstring(self.mo.u32(proto + 4)))
        return out

    # ------------------------------------------------------------- parsing

    def _parse_nonlazy(self) -> None:
        self.nonlazy_classes = set(self._ptr_list("__DATA", "__objc_nlclslist"))

    def _class_ro(self, class_addr: int) -> int:
        data = self.mo.u32(class_addr + 16)
        return data & ~3

    def _parse_classes(self) -> None:
        """Every class in the list, and the ones that cannot be read skipped.

        An entry that does not point at a class_t used to end the parse, and
        the caller that wants this -- MachO._function_starts_from_objc -- ends
        it inside a bare `except Exception: return`, so one bad pointer cost an
        image every method it had. A dump whose __objc_classlist begins with
        two bad entries and then holds hundreds of addresses that are perfectly
        good is left, reading none of them, with no function starts from any of
        the three sources and nothing to descend from.

        Counted rather than passed over in silence. A class this cannot read is
        a class whose methods are missing from every inventory built on top of
        this, and that is worth a number even when the rest of the image is
        fine.
        """
        for class_addr in self._ptr_list("__DATA", "__objc_classlist"):
            if class_addr == 0:
                continue
            try:
                self.classes.append(self._read_class(class_addr))
            except Exception as e:
                self.unreadable_classes.append(f"{class_addr:#x}: {e}")

    def _read_class(self, class_addr: int) -> ObjCClass:
        super_addr = self.mo.u32(class_addr + 4)
        ro = self._class_ro(class_addr)
        (
            flags,
            inst_start,
            inst_size,
            _ivar_layout,
            name_p,
            methods_p,
            protos_p,
            ivars_p,
            _weak_layout,
            _props_p,
        ) = struct.unpack("<10I", self.mo.read(ro, CLASS_RO_T_SIZE))

        # An external superclass leaves the field at 0 with a bind record on it.
        bound = self.bind_at.get(class_addr + 4)
        if bound:
            super_name = _strip_class_sym(bound)
            super_external = True
        elif super_addr:
            sro = self._class_ro(super_addr)
            super_name = self.mo.cstring(self.mo.u32(sro + 16))
            super_external = False
        else:
            super_name = ""
            super_external = False

        cls = ObjCClass(
            addr=class_addr,
            name=self.mo.cstring(name_p),
            superclass_addr=super_addr,
            superclass_name=super_name,
            superclass_external=super_external,
            instance_start=inst_start,
            instance_size=inst_size,
            flags=flags,
            methods=self._method_list(methods_p),
            ivars=self._ivar_list(ivars_p),
            protocols=self._protocol_list(protos_p),
        )

        # metaclass holds the class methods
        meta_addr = self.mo.u32(class_addr)
        if meta_addr and not self.bind_at.get(class_addr):
            try:
                mro = self._class_ro(meta_addr)
                meta_methods_p = struct.unpack("<I", self.mo.read(mro + 20, 4))[0]
                cls.class_methods = self._method_list(meta_methods_p)
            except ValueError:
                pass
        return cls

    def _parse_categories(self) -> None:
        # Skipped rather than fatal, for the reason _parse_classes gives.
        for cat_addr in self._ptr_list("__DATA", "__objc_catlist"):
            if cat_addr == 0:
                continue
            try:
                name_p, cls_p, inst_m, cls_m, _protos, _props = struct.unpack(
                    "<6I", self.mo.read(cat_addr, CATEGORY_T_SIZE)
                )
                bound = self.bind_at.get(cat_addr + 4)
                if bound:
                    cls_name, external = _strip_class_sym(bound), True
                elif cls_p:
                    cls_name = self.mo.cstring(self.mo.u32(self._class_ro(cls_p) + 16))
                    external = False
                else:
                    cls_name, external = "?", False
                self.categories.append(
                    ObjCCategory(
                        addr=cat_addr,
                        name=self.mo.cstring(name_p),
                        cls_name=cls_name,
                        cls_external=external,
                        methods=self._method_list(inst_m),
                        class_methods=self._method_list(cls_m),
                    )
                )

            except Exception as e:
                self.unreadable_classes.append(f"category {cat_addr:#x}: {e}")

    def _parse_selrefs(self) -> None:
        seen: set[str] = set()
        for p in self._ptr_list("__DATA", "__objc_selrefs"):
            if not p:
                continue
            s = self.mo.cstring(p)
            if s not in seen:
                seen.add(s)
                self.selectors.append(s)
        self.selectors.sort()

    def _parse_classrefs(self) -> None:
        for segname, sect, out in (
            ("__DATA", "__objc_classrefs", self.external_classrefs),
            ("__DATA", "__objc_superrefs", self.external_superrefs),
        ):
            sec = self.mo.section(segname, sect)
            if sec is None:
                continue
            for i in range(sec.size // 4):
                addr = sec.addr + i * 4
                bound = self.bind_at.get(addr)
                if bound:
                    out.append(_strip_class_sym(bound))
        self.external_classrefs = sorted(set(self.external_classrefs))
        self.external_superrefs = sorted(set(self.external_superrefs))

    # ------------------------------------------------------------- queries

    def imp_map(self) -> dict[int, str]:
        """address -> '-[Class sel]' for every method implemented in this image."""
        out: dict[int, str] = {}
        for c in self.classes:
            for m in c.methods:
                out[m.addr] = f"-[{c.name} {m.name}]"
            for m in c.class_methods:
                out[m.addr] = f"+[{c.name} {m.name}]"
        for cat in self.categories:
            for m in cat.methods:
                out[m.addr] = f"-[{cat.cls_name}({cat.name}) {m.name}]"
            for m in cat.class_methods:
                out[m.addr] = f"+[{cat.cls_name}({cat.name}) {m.name}]"
        return out

    def subclassed_native_classes(self) -> dict[str, list[str]]:
        """native class name -> guest subclasses of it. The native->guest bridge
        has to synthesise a real ObjC class for every one of these."""
        out: dict[str, list[str]] = {}
        for c in self.classes:
            if c.superclass_external:
                out.setdefault(c.superclass_name, []).append(c.name)
        return {k: sorted(v) for k, v in sorted(out.items())}


def _strip_class_sym(sym: str) -> str:
    for prefix in ("_OBJC_CLASS_$_", "_OBJC_METACLASS_$_"):
        if sym.startswith(prefix):
            return sym[len(prefix) :]
    return sym.lstrip("_")
