#ifndef FLUTTER_SECURE_STORAGE_LINUX_KEYRING_WORKER_H_
#define FLUTTER_SECURE_STORAGE_LINUX_KEYRING_WORKER_H_

#include <gio/gio.h>

class KeyringWorker {
 public:
  using ThreadStarter = GThread* (*)(const gchar*, GThreadFunc, gpointer,
                                     GError**);

  explicit KeyringWorker(GMainContext* context = g_main_context_default(),
                         ThreadStarter start_thread = g_thread_try_new)
      : context_(g_main_context_ref(context)),
        queue_(g_async_queue_new()),
        cancellable_(g_cancellable_new()) {
    thread_ = start_thread("libsecret-keyring", run_work, this,
                           &startup_error_);
    if (thread_ == nullptr && startup_error_ == nullptr) {
      startup_error_ = g_error_new_literal(
          g_quark_from_static_string("keyring-worker"), 1,
          "Could not start keyring worker");
    }
  }

  ~KeyringWorker() {
    g_cancellable_cancel(cancellable_);
    if (thread_ != nullptr) {
      g_async_queue_push(queue_, stop_token());
      g_thread_join(thread_);
    }
    g_async_queue_unref(queue_);
    g_object_unref(cancellable_);
    if (startup_error_ != nullptr) g_error_free(startup_error_);
    g_main_context_unref(context_);
  }

  KeyringWorker(const KeyringWorker&) = delete;
  KeyringWorker& operator=(const KeyringWorker&) = delete;

  gboolean submit(GFunc work, GSourceFunc completion, gpointer data,
                  GError** error = nullptr) {
    if (thread_ == nullptr) {
      if (error != nullptr) *error = g_error_copy(startup_error_);
      return FALSE;
    }

    auto* item = new WorkItem{work, completion, data,
                              g_main_context_ref(context_)};
    g_async_queue_push(queue_, item);
    return TRUE;
  }

 private:
  struct WorkItem {
    GFunc work;
    GSourceFunc completion;
    gpointer data;
    GMainContext* context;
  };

  static gpointer stop_token() {
    static int token;
    return &token;
  }

  static gpointer run_work(gpointer data) {
    auto* worker = static_cast<KeyringWorker*>(data);
    while (true) {
      gpointer queued = g_async_queue_pop(worker->queue_);
      if (queued == stop_token()) return nullptr;

      auto* item = static_cast<WorkItem*>(queued);
      item->work(item->data, worker->cancellable_);
      GSource* source = g_idle_source_new();
      g_source_set_callback(source, item->completion, item->data, nullptr);
      g_source_attach(source, item->context);
      g_source_unref(source);
      g_main_context_unref(item->context);
      delete item;
    }
  }

  GMainContext* context_;
  GAsyncQueue* queue_;
  GCancellable* cancellable_;
  GThread* thread_ = nullptr;
  GError* startup_error_ = nullptr;
};

#endif  // FLUTTER_SECURE_STORAGE_LINUX_KEYRING_WORKER_H_
