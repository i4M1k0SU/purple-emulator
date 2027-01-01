#pragma once

namespace ios32 {

// The version of iOS that gave a framework's class an instance method or an
// accessor of this name, for a class older than iOS 10 and a name that came
// with iOS 10 or later; 0 for every other. Only what the class itself was
// given: the classes above it are asked one by one. The rows are made of the
// SDK's headers by the build (tools/generate_taken_names.py).
unsigned versionThatTook(const char* class_name, const char* selector);

}  // namespace ios32
