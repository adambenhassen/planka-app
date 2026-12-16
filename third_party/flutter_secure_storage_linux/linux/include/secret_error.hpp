#ifndef FLUTTER_SECURE_STORAGE_LINUX_SECRET_ERROR_H_
#define FLUTTER_SECURE_STORAGE_LINUX_SECRET_ERROR_H_

#include <glib.h>

#include <exception>
#include <string>
#include <typeinfo>
#include <utility>

class SecretServiceError final : public std::exception {
 public:
  SecretServiceError(std::string code, std::string message)
      : code_(std::move(code)), message_(std::move(message)) {}

  const std::string& code() const noexcept { return code_; }
  const char* what() const noexcept override { return message_.c_str(); }

 private:
  std::string code_;
  std::string message_;
};

struct KeyringStorageError {
  std::string code;
  std::string message;
  std::string type;
};

inline KeyringStorageError map_storage_exception(
    const std::exception& error) {
  return {"StorageError", "Keyring operation failed", typeid(error).name()};
}

inline KeyringStorageError map_unknown_storage_exception() {
  return {"StorageError", "Unknown keyring error", "unknown"};
}

[[noreturn]] inline void throw_libsecret_error(
    const GError* error, const char* code = "Libsecret error") {
  throw SecretServiceError(
      code, error == nullptr ? "Secret Service operation failed"
                             : error->message);
}

inline void check_keyring_unlock_result(gint unlock_count,
                                        const GError* error) {
  if (unlock_count < 0) {
    throw_libsecret_error(error, "KeyringUnavailable");
  }
  if (unlock_count == 0) {
    throw SecretServiceError("KeyringLocked", "The default keyring is locked");
  }
}

inline std::string keyring_error_log_line(const std::string& code,
                                          const std::string& message,
                                          const std::string& type = {}) {
  if (code == "StorageError") {
    return type.empty() ? "libsecret_error: StorageError"
                        : "libsecret_error: StorageError (" + type + ")";
  }
  return "libsecret_error: " + message;
}

inline void log_keyring_error(const std::string& code,
                              const std::string& message,
                              const std::string& type = {}) {
  const std::string line = keyring_error_log_line(code, message, type);
  g_warning("%s", line.c_str());
}

#endif  // FLUTTER_SECURE_STORAGE_LINUX_SECRET_ERROR_H_
