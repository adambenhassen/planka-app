#include <atomic>

#include <glib.h>

#include "include/keyring_worker.hpp"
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
  } catch (const std::string& error) {
    g_assert_cmpstr(error.c_str(), ==, "simulated libsecret failure");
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
  return g_test_run();
}
