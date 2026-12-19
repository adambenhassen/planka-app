#ifndef FLUTTER_SECURE_STORAGE_LINUX_KEYRING_VALUE_H_
#define FLUTTER_SECURE_STORAGE_LINUX_KEYRING_VALUE_H_

#include "json.hpp"

#include <stdexcept>
#include <string>

struct KeyringValue {
  bool present;
  std::string value;
};

inline KeyringValue decode_keyring_value(const nlohmann::json& root,
                                         const std::string& key) {
  if (!root.is_object()) {
    throw std::runtime_error("keyring data is not an object");
  }

  const auto entry = root.find(key);
  if (entry == root.end()) {
    return {false, ""};
  }
  if (!entry->is_string()) {
    throw std::runtime_error("keyring value is not a string");
  }
  return {true, entry->get<std::string>()};
}

inline void validate_keyring_values(const nlohmann::json& values) {
  if (!values.is_object()) {
    throw std::runtime_error("keyring data is not an object");
  }
  for (const auto& entry : values.items()) {
    if (!entry.value().is_string()) {
      throw std::runtime_error("keyring value is not a string");
    }
  }
}

#endif  // FLUTTER_SECURE_STORAGE_LINUX_KEYRING_VALUE_H_
