#ifndef FLUTTER_SECURE_STORAGE_LINUX_SECRET_ERROR_H_
#define FLUTTER_SECURE_STORAGE_LINUX_SECRET_ERROR_H_

#include <glib.h>

#include <string>

[[noreturn]] inline void throw_libsecret_error(const GError* error) {
  throw std::string(error->message);
}

#endif  // FLUTTER_SECURE_STORAGE_LINUX_SECRET_ERROR_H_
