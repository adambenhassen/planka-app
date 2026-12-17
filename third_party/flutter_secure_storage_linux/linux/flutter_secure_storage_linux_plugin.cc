#include "include/flutter_secure_storage_linux/flutter_secure_storage_linux_plugin.h"
#include "include/Secret.hpp"
#include "include/json.hpp"
#include "include/keyring_value.hpp"
#include "include/keyring_worker.hpp"

#include <cstring>
#include <memory>
#include <string>

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>
#include <libsecret/secret.h>

#define flutter_secure_storage_linux_plugin(obj)                                     \
  (G_TYPE_CHECK_INSTANCE_CAST((obj), flutter_secure_storage_linux_plugin_get_type(), \
                              FlutterSecureStorageLinuxPlugin))

struct _FlutterSecureStorageLinuxPlugin {
  GObject parent_instance;
};

G_DEFINE_TYPE(FlutterSecureStorageLinuxPlugin, flutter_secure_storage_linux_plugin,
              g_object_get_type())

namespace {

enum class ResultType { empty, string, map, boolean };

struct MethodTask {
  FlMethodCall* method_call = nullptr;
  std::string method;
  std::string key;
  std::string value;
  ResultType result_type = ResultType::empty;
  std::string string_result;
  nlohmann::json map_result;
  bool boolean_result = false;
  std::string error_code;
  std::string error_message;
  std::string error_type;
};

SecretStorage keyring;
std::unique_ptr<KeyringWorker> keyring_worker;

void respond_immediately(FlMethodCall* method_call,
                         FlMethodResponse* response) {
  fl_method_call_respond(method_call, response, nullptr);
}

void run_keyring_operation(gpointer data, gpointer user_data) {
  auto* task = static_cast<MethodTask*>(data);
  auto* cancellable = G_CANCELLABLE(user_data);
  try {
    if (task->method == "write") {
      keyring.addItem(task->key.c_str(), task->value.c_str(), cancellable);
    } else if (task->method == "read") {
      const KeyringValue value =
          keyring.getItem(task->key.c_str(), cancellable);
      if (value.present) {
        task->string_result = value.value;
        task->result_type = ResultType::string;
      }
    } else if (task->method == "readAll") {
      task->map_result = keyring.readFromKeyring(cancellable);
      validate_keyring_values(task->map_result);
      task->result_type = ResultType::map;
    } else if (task->method == "delete") {
      keyring.deleteItem(task->key.c_str(), cancellable);
    } else if (task->method == "deleteAll") {
      keyring.deleteKeyring(cancellable);
    } else if (task->method == "containsKey") {
      task->boolean_result =
          keyring.readFromKeyring(cancellable).contains(task->key.c_str());
      task->result_type = ResultType::boolean;
    }
  } catch (const SecretServiceError& error) {
    task->error_code = error.code();
    task->error_message = error.what();
  } catch (const std::exception& error) {
    const KeyringStorageError mapped = map_storage_exception(error);
    task->error_code = mapped.code;
    task->error_message = mapped.message;
    task->error_type = mapped.type;
  } catch (...) {
    const KeyringStorageError mapped = map_unknown_storage_exception();
    task->error_code = mapped.code;
    task->error_message = mapped.message;
    task->error_type = mapped.type;
  }
}

FlValue* map_value(const nlohmann::json& values) {
  FlValue* result = fl_value_new_map();
  for (const auto& each : values.items()) {
    const std::string value = each.value().get<std::string>();
    fl_value_set_string_take(result, each.key().c_str(),
                             fl_value_new_string(value.c_str()));
  }
  return result;
}

gboolean respond_to_keyring_operation(gpointer data) {
  auto* task = static_cast<MethodTask*>(data);
  g_autoptr(FlMethodResponse) response = nullptr;

  if (!task->error_code.empty()) {
    g_autofree gchar* safe =
        g_utf8_make_valid(task->error_message.c_str(), -1);
    log_keyring_error(task->error_code, task->error_message,
                      task->error_type);
    response = FL_METHOD_RESPONSE(fl_method_error_response_new(
        task->error_code.c_str(), safe, nullptr));
  } else {
    g_autoptr(FlValue) value = nullptr;
    switch (task->result_type) {
      case ResultType::empty:
        break;
      case ResultType::string:
        value = fl_value_new_string(task->string_result.c_str());
        break;
      case ResultType::map:
        value = map_value(task->map_result);
        break;
      case ResultType::boolean:
        value = fl_value_new_bool(task->boolean_result);
        break;
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(value));
  }

  fl_method_call_respond(task->method_call, response, nullptr);
  g_object_unref(task->method_call);
  delete task;
  return G_SOURCE_REMOVE;
}

void flutter_secure_storage_linux_plugin_handle_method_call(
    FlMethodCall* method_call) {
  const gchar* method = fl_method_call_get_name(method_call);
  const bool needs_key = std::strcmp(method, "read") == 0 ||
                         std::strcmp(method, "write") == 0 ||
                         std::strcmp(method, "delete") == 0 ||
                         std::strcmp(method, "containsKey") == 0;
  const bool needs_value = std::strcmp(method, "write") == 0;
  const bool supported = needs_key || std::strcmp(method, "readAll") == 0 ||
                         std::strcmp(method, "deleteAll") == 0;
  if (!supported) {
    g_autoptr(FlMethodResponse) response =
        FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
    respond_immediately(method_call, response);
    return;
  }

  FlValue* args = fl_method_call_get_args(method_call);
  if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    g_autoptr(FlMethodResponse) response = FL_METHOD_RESPONSE(
        fl_method_error_response_new("Bad arguments",
                                     "args given to function is not a map",
                                     nullptr));
    respond_immediately(method_call, response);
    return;
  }

  FlValue* key = fl_value_lookup_string(args, "key");
  FlValue* value = fl_value_lookup_string(args, "value");
  if ((needs_key &&
       (key == nullptr || fl_value_get_type(key) != FL_VALUE_TYPE_STRING)) ||
      (needs_value &&
       (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_STRING))) {
    g_autoptr(FlMethodResponse) response = FL_METHOD_RESPONSE(
        fl_method_error_response_new("Bad arguments",
                                     "Key or Value was null", nullptr));
    respond_immediately(method_call, response);
    return;
  }

  auto* task = new MethodTask{};
  task->method_call = FL_METHOD_CALL(g_object_ref(method_call));
  task->method = method;
  if (key != nullptr) task->key = fl_value_get_string(key);
  if (value != nullptr) task->value = fl_value_get_string(value);
  g_autoptr(GError) error = nullptr;
  if (!keyring_worker->submit(run_keyring_operation,
                              respond_to_keyring_operation, task, &error)) {
    const gchar* message =
        error == nullptr ? "Unable to queue keyring operation" : error->message;
    g_autofree gchar* safe = g_utf8_make_valid(message, -1);
    g_autoptr(FlMethodResponse) response = FL_METHOD_RESPONSE(
        fl_method_error_response_new("StorageError", safe, nullptr));
    respond_immediately(method_call, response);
    g_object_unref(task->method_call);
    delete task;
  }
}

}  // namespace

static void flutter_secure_storage_linux_plugin_dispose(GObject* object) {
  G_OBJECT_CLASS(flutter_secure_storage_linux_plugin_parent_class)->dispose(
      object);
}

static void flutter_secure_storage_linux_plugin_class_init(
    FlutterSecureStorageLinuxPluginClass* klass) {
  G_OBJECT_CLASS(klass)->dispose = flutter_secure_storage_linux_plugin_dispose;
}

static void flutter_secure_storage_linux_plugin_init(
    FlutterSecureStorageLinuxPlugin*) {}

static void method_call_cb(FlMethodChannel*, FlMethodCall* method_call,
                           gpointer) {
  flutter_secure_storage_linux_plugin_handle_method_call(method_call);
}

void flutter_secure_storage_linux_plugin_register_with_registrar(
    FlPluginRegistrar* registrar) {
  if (!keyring_worker) keyring_worker = std::make_unique<KeyringWorker>();

  FlutterSecureStorageLinuxPlugin* plugin = flutter_secure_storage_linux_plugin(
      g_object_new(flutter_secure_storage_linux_plugin_get_type(), nullptr));

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_autoptr(FlMethodChannel) channel = fl_method_channel_new(
      fl_plugin_registrar_get_messenger(registrar),
      "plugins.it_nomads.com/flutter_secure_storage", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      channel, method_call_cb, g_object_ref(plugin), g_object_unref);
  g_autofree gchar* label =
      g_strdup_printf("%s/FlutterSecureStorage", APPLICATION_ID);
  g_autofree gchar* account =
      g_strdup_printf("%s.secureStorage", APPLICATION_ID);
  keyring.setLabel(label);
  keyring.addAttribute("account", account);
  g_object_unref(plugin);
}
