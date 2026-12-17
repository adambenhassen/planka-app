#include <atomic>
#include <cstring>
#include <memory>
#include <stdexcept>
#include <typeinfo>

#include <glib.h>

#include "include/Secret.hpp"
#include "include/keyring_worker.hpp"
#include "include/keyring_value.hpp"
#include "include/secret_error.hpp"

namespace {

struct WorkerState {
  explicit WorkerState(GMainLoop* main_loop) : loop(main_loop) {}

  GMainLoop* loop;
  std::atomic<bool> work_finished{false};
  bool main_loop_responsive = false;
};

void blocking_work(gpointer data, gpointer) {
  auto* state = static_cast<WorkerState*>(data);
  g_usleep(100 * G_TIME_SPAN_MILLISECOND);
  state->work_finished.store(true);
}

gboolean check_responsive(gpointer data) {
  auto* state = static_cast<WorkerState*>(data);
  state->main_loop_responsive = !state->work_finished.load();
  return G_SOURCE_REMOVE;
}

gboolean finish_work(gpointer data) {
  auto* state = static_cast<WorkerState*>(data);
  g_main_loop_quit(state->loop);
  return G_SOURCE_REMOVE;
}

struct FailedStartState {
  guint work_count = 0;
  guint completion_count = 0;
};

void count_work(gpointer data, gpointer) {
  auto* state = static_cast<FailedStartState*>(data);
  ++state->work_count;
}

gboolean count_completion(gpointer data) {
  auto* state = static_cast<FailedStartState*>(data);
  ++state->completion_count;
  return G_SOURCE_REMOVE;
}

struct ShutdownState {
  GMutex mutex;
  GCond condition;
  bool started = false;
  bool cancelled = false;
  bool finished = false;
  guint completion_count = 0;
};

void mark_cancelled(GCancellable*, gpointer data) {
  auto* state = static_cast<ShutdownState*>(data);
  g_mutex_lock(&state->mutex);
  state->cancelled = true;
  g_cond_signal(&state->condition);
  g_mutex_unlock(&state->mutex);
}

void wait_for_cancellation(gpointer data, gpointer cancellable_data) {
  auto* state = static_cast<ShutdownState*>(data);
  auto* cancellable = G_CANCELLABLE(cancellable_data);
  g_mutex_lock(&state->mutex);
  state->started = true;
  g_cond_signal(&state->condition);
  g_mutex_unlock(&state->mutex);

  const gulong handler = g_cancellable_connect(
      cancellable, G_CALLBACK(mark_cancelled), state, nullptr);
  g_mutex_lock(&state->mutex);
  while (!state->cancelled) {
    g_cond_wait(&state->condition, &state->mutex);
  }
  state->finished = true;
  g_mutex_unlock(&state->mutex);
  if (handler != 0) g_cancellable_disconnect(cancellable, handler);
}

gboolean complete_shutdown_work(gpointer data) {
  auto* state = static_cast<ShutdownState*>(data);
  ++state->completion_count;
  return G_SOURCE_REMOVE;
}

GQuark worker_test_error_quark() {
  return g_quark_from_static_string("keyring-worker-test");
}

GThread* fail_thread_start(const gchar*, GThreadFunc, gpointer,
                           GError** error) {
  g_set_error_literal(error, worker_test_error_quark(), 1,
                      "simulated worker startup failure");
  return nullptr;
}

void test_main_loop_stays_responsive() {
  WorkerState state(g_main_loop_new(nullptr, FALSE));
  KeyringWorker worker;
  g_timeout_add(10, check_responsive, &state);

  g_autoptr(GError) error = nullptr;
  g_assert_true(worker.submit(blocking_work, finish_work, &state, &error));
  g_assert_no_error(error);

  g_main_loop_run(state.loop);

  g_assert_true(state.main_loop_responsive);
  g_assert_true(state.work_finished.load());
  g_main_loop_unref(state.loop);
}

void test_libsecret_error_message_is_owned() {
  try {
    g_autoptr(GError) error = g_error_new_literal(
        g_quark_from_static_string("libsecret-test"), 1,
        "simulated libsecret failure");
    throw_libsecret_error(error);
  } catch (const SecretServiceError& error) {
    g_assert_cmpstr(error.code().c_str(), ==, "Libsecret error");
    g_assert_cmpstr(error.what(), ==, "simulated libsecret failure");
    return;
  }

  g_assert_not_reached();
}

void test_keyring_unavailable_error_keeps_code_and_message() {
  try {
    g_autoptr(GError) error = g_error_new_literal(
        g_quark_from_static_string("libsecret-test"), 1,
        "Secret Service is not available");
    throw_libsecret_error(error, "KeyringUnavailable");
  } catch (const SecretServiceError& error) {
    g_assert_cmpstr(error.code().c_str(), ==, "KeyringUnavailable");
    g_assert_cmpstr(error.what(), ==, "Secret Service is not available");
    return;
  }

  g_assert_not_reached();
}

void test_storage_error_log_omits_error_message() {
  g_test_expect_message(nullptr, G_LOG_LEVEL_WARNING,
                        "libsecret_error: StorageError");
  log_keyring_error("StorageError", "parse error includes secret-token");
  g_test_assert_expected_messages();
}

void test_storage_exception_mapping_logs_type_without_stored_value() {
  const std::runtime_error error("parse error includes secret-token");
  const KeyringStorageError mapped = map_storage_exception(error);

  g_assert_cmpstr(mapped.code.c_str(), ==, "StorageError");
  g_assert_cmpstr(mapped.message.c_str(), ==, "Keyring operation failed");
  g_assert_cmpstr(mapped.type.c_str(), ==, typeid(error).name());
  g_assert_null(std::strstr(mapped.message.c_str(), "secret-token"));

  const std::string log_line =
      keyring_error_log_line(mapped.code, mapped.message, mapped.type);
  g_assert_nonnull(std::strstr(log_line.c_str(), mapped.type.c_str()));
  g_assert_null(std::strstr(log_line.c_str(), "secret-token"));
}

void test_failed_worker_start_returns_one_error_without_running_work() {
  GMainContext* context = g_main_context_new();
  KeyringWorker worker(context, fail_thread_start);
  FailedStartState state;
  GError* error = nullptr;

  g_assert_false(worker.submit(count_work, count_completion, &state, &error));
  g_assert_error(error, worker_test_error_quark(), 1);
  g_clear_error(&error);
  while (g_main_context_iteration(context, FALSE)) {
  }

  g_assert_cmpuint(state.work_count, ==, 0);
  g_assert_cmpuint(state.completion_count, ==, 0);
  g_main_context_unref(context);
}

void test_shutdown_cancels_in_flight_work_before_joining() {
  GMainContext* context = g_main_context_new();
  auto worker = std::make_unique<KeyringWorker>(context);
  ShutdownState state{};
  g_mutex_init(&state.mutex);
  g_cond_init(&state.condition);
  g_autoptr(GError) error = nullptr;

  g_assert_true(worker->submit(wait_for_cancellation, complete_shutdown_work,
                               &state, &error));
  g_assert_no_error(error);

  g_mutex_lock(&state.mutex);
  while (!state.started) {
    g_cond_wait(&state.condition, &state.mutex);
  }
  g_mutex_unlock(&state.mutex);

  worker.reset();

  g_assert_true(state.cancelled);
  g_assert_true(state.finished);
  g_assert_true(g_main_context_iteration(context, FALSE));
  g_assert_cmpuint(state.completion_count, ==, 1);
  g_cond_clear(&state.condition);
  g_mutex_clear(&state.mutex);
  g_main_context_unref(context);
}

void test_keyring_decoder_distinguishes_missing_empty_and_wrong_type() {
  const auto missing =
      decode_keyring_value(nlohmann::json::object(), "accountRemovalFailures");
  g_assert_false(missing.present);

  const auto empty = decode_keyring_value(
      nlohmann::json{{"accountRemovalFailures", ""}},
      "accountRemovalFailures");
  g_assert_true(empty.present);
  g_assert_cmpstr(empty.value.c_str(), ==, "");

  try {
    decode_keyring_value(nlohmann::json{{"accountRemovalFailures", 7}},
                         "accountRemovalFailures");
  } catch (const std::runtime_error&) {
    return;
  }
  g_assert_not_reached();
}

void test_read_all_rejects_non_string_values_as_storage_errors() {
  const nlohmann::json values{{"valid", "token"}, {"invalid", 7}};
  try {
    validate_keyring_values(values);
  } catch (const std::runtime_error& error) {
    const KeyringStorageError mapped = map_storage_exception(error);
    g_assert_cmpstr(mapped.code.c_str(), ==, "StorageError");
    g_assert_cmpstr(mapped.message.c_str(), ==, "Keyring operation failed");
    return;
  }
  g_assert_not_reached();
}

void test_schema_name_stays_stable_after_label_registration() {
  SecretStorage storage;
  storage.setLabel("app.planka.planka_app/FlutterSecureStorage");

  g_assert_cmpstr(storage.getSchemaName(), ==,
                  "app.planka.planka_app/FlutterSecureStorage");
}

void test_only_positive_unlock_count_proceeds() {
  check_keyring_unlock_result(1, nullptr);

  bool zero_count_was_locked = false;
  try {
    check_keyring_unlock_result(0, nullptr);
  } catch (const SecretServiceError& error) {
    g_assert_cmpstr(error.code().c_str(), ==, "KeyringLocked");
    zero_count_was_locked = true;
  }
  g_assert_true(zero_count_was_locked);

  g_autoptr(GError) error = g_error_new_literal(
      g_quark_from_static_string("libsecret-test"), 2,
      "simulated unlock service failure");
  try {
    check_keyring_unlock_result(-1, error);
  } catch (const SecretServiceError& unlock_error) {
    g_assert_cmpstr(unlock_error.code().c_str(), ==, "KeyringUnavailable");
    g_assert_cmpstr(unlock_error.what(), ==, "simulated unlock service failure");
    return;
  }
  g_assert_not_reached();
}

}  // namespace

int main(int argc, char** argv) {
  g_test_init(&argc, &argv, nullptr);
  g_test_add_func("/keyring_worker/main_loop_stays_responsive",
                  test_main_loop_stays_responsive);
  g_test_add_func("/keyring_worker/libsecret_error_message_is_owned",
                  test_libsecret_error_message_is_owned);
  g_test_add_func(
      "/keyring_worker/keyring_unavailable_error_keeps_code_and_message",
      test_keyring_unavailable_error_keeps_code_and_message);
  g_test_add_func("/keyring_worker/storage_error_log_omits_error_message",
                  test_storage_error_log_omits_error_message);
  g_test_add_func(
      "/keyring_worker/storage_exception_mapping_logs_type_without_stored_value",
      test_storage_exception_mapping_logs_type_without_stored_value);
  g_test_add_func(
      "/keyring_worker/failed_worker_start_returns_one_error_without_running_work",
      test_failed_worker_start_returns_one_error_without_running_work);
  g_test_add_func(
      "/keyring_worker/shutdown_cancels_in_flight_work_before_joining",
      test_shutdown_cancels_in_flight_work_before_joining);
  g_test_add_func(
      "/keyring_worker/decoder_distinguishes_missing_empty_and_wrong_type",
      test_keyring_decoder_distinguishes_missing_empty_and_wrong_type);
  g_test_add_func(
      "/keyring_worker/read_all_rejects_non_string_values_as_storage_errors",
      test_read_all_rejects_non_string_values_as_storage_errors);
  g_test_add_func(
      "/keyring_worker/schema_name_stays_stable_after_label_registration",
      test_schema_name_stays_stable_after_label_registration);
  g_test_add_func("/keyring_worker/only_positive_unlock_count_proceeds",
                  test_only_positive_unlock_count_proceeds);
  return g_test_run();
}
