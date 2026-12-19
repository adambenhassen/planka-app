#include "FHashTable.hpp"
#include "json.hpp"
#include "keyring_value.hpp"
#include "secret_error.hpp"
#include <libsecret/secret.h>
#include <memory>
#include <stdexcept>
#include <string>

#define secret_autofree _GLIB_CLEANUP(secret_cleanup_free)
static inline void secret_cleanup_free(gchar **p) { secret_password_free(*p); }

#ifdef APPLICATION_ID
static constexpr char kKeyringSchemaName[] =
    APPLICATION_ID "/FlutterSecureStorage";
#else
static constexpr char kKeyringSchemaName[] =
    "app.planka.planka_app/FlutterSecureStorage";
#endif

class SecretStorage {
  FHashTable m_attributes;
  std::string label;
  SecretSchema the_schema;

public:
  const char *getLabel() { return label.c_str(); }
  const char *getSchemaName() const { return the_schema.name; }
  void setLabel(const char *label) { this->label = label; }

  SecretStorage(const char *_label = "default") : label(_label) {
    the_schema = {kKeyringSchemaName,
                  SECRET_SCHEMA_NONE,
                  {
                      {"account", SECRET_SCHEMA_ATTRIBUTE_STRING},
                  },
                  0,
                  nullptr,
                  nullptr,
                  nullptr,
                  nullptr,
                  nullptr,
                  nullptr,
                  nullptr};
  }

  void addAttribute(const char *key, const char *value) {
    m_attributes.insert(key, value);
  }

  bool addItem(const char *key, const char *value,
               GCancellable *cancellable) {
    nlohmann::json root = readFromKeyring(cancellable);
    root[key] = value;
    return storeToKeyring(root, cancellable);
  }

  KeyringValue getItem(const char *key, GCancellable *cancellable) {
    return decode_keyring_value(readFromKeyring(cancellable), key);
  }

  void deleteItem(const char *key, GCancellable *cancellable) {
    nlohmann::json root = readFromKeyring(cancellable);
    if (!root.is_object())
      throw std::runtime_error("keyring data is not an object");
    if (root.empty()) return;
    root.erase(key);
    storeToKeyring(root, cancellable);
  }

  bool deleteKeyring(GCancellable *cancellable) {
    warmupKeyring(cancellable);
    return this->storeToKeyring(nlohmann::json::object(), cancellable);
  }

  bool storeToKeyring(nlohmann::json value, GCancellable *cancellable) {
    const std::string output = value.dump();
    g_autoptr(GError) err = nullptr;
    bool result = secret_password_storev_sync(
        &the_schema, m_attributes.getGHashTable(), nullptr, label.c_str(),
        output.c_str(), cancellable, &err);

    if (err) {
      throw_libsecret_error(err);
    }

    return result;
  }

  nlohmann::json readFromKeyring(GCancellable *cancellable) {
    nlohmann::json value = nlohmann::json::object();
    g_autoptr(GError) err = nullptr;

    warmupKeyring(cancellable);

    secret_autofree gchar *result = secret_password_lookupv_sync(
        &the_schema, m_attributes.getGHashTable(), cancellable, &err);

    if (err) {
      throw_libsecret_error(err);
    }
    if (result != NULL) {
      value = nlohmann::json::parse(result);
    }
    return value;
  }

private:
  // Ensures the default keyring is accessible. Uses the libsecret service API
  // to report service failures separately from a locked keyring so callers can
  // surface the right error code to Dart.
  // Loading all collections also resolves cold-keyring lookup failures:
  // https://gitlab.gnome.org/GNOME/gnome-keyring/-/issues/89
  void warmupKeyring(GCancellable *cancellable) {
    g_autoptr(GError) err = nullptr;

    SecretService *service = secret_service_get_sync(
        static_cast<SecretServiceFlags>(SECRET_SERVICE_OPEN_SESSION | SECRET_SERVICE_LOAD_COLLECTIONS),
        cancellable, &err);

    if (!service) {
      throw_libsecret_error(err, "KeyringUnavailable");
    }

    SecretCollection *collection = secret_collection_for_alias_sync(
        service, SECRET_COLLECTION_DEFAULT, SECRET_COLLECTION_NONE, cancellable,
        &err);

    if (!collection) {
      g_object_unref(service);
      throw_libsecret_error(err, "KeyringUnavailable");
    }

    if (!secret_collection_get_locked(collection)) {
      g_object_unref(collection);
      g_object_unref(service);
      return;
    }

    GList *to_unlock = g_list_append(nullptr, collection);
    GList *unlocked_out = nullptr;
    gint n = secret_service_unlock_sync(service, to_unlock, cancellable,
                                        &unlocked_out, &err);
    g_list_free(to_unlock);
    if (unlocked_out) {
      g_list_free_full(unlocked_out, g_object_unref);
    }
    g_object_unref(collection);
    g_object_unref(service);

    check_keyring_unlock_result(n, err);
  }
};
