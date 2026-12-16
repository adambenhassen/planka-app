#ifndef FLUTTER_SECURE_STORAGE_LINUX_KEYRING_WORKER_H_
#define FLUTTER_SECURE_STORAGE_LINUX_KEYRING_WORKER_H_

#include <glib.h>

class KeyringWorker {
 public:
  explicit KeyringWorker(GMainContext* context = g_main_context_default())
      : context_(g_main_context_ref(context)),
        pool_(g_thread_pool_new(run_work, nullptr, 1, FALSE, nullptr)) {}

  ~KeyringWorker() {
    g_thread_pool_free(pool_, FALSE, FALSE);
    g_main_context_unref(context_);
  }

  KeyringWorker(const KeyringWorker&) = delete;
  KeyringWorker& operator=(const KeyringWorker&) = delete;

  gboolean submit(GFunc work, GSourceFunc completion, gpointer data,
                  GError** error = nullptr) {
    auto* item = new WorkItem{work, completion, data,
                              g_main_context_ref(context_)};
    if (g_thread_pool_push(pool_, item, error)) {
      return TRUE;
    }
    g_main_context_unref(item->context);
    delete item;
    return FALSE;
  }

 private:
  struct WorkItem {
    GFunc work;
    GSourceFunc completion;
    gpointer data;
    GMainContext* context;
  };

  static void run_work(gpointer data, gpointer) {
    auto* item = static_cast<WorkItem*>(data);
    item->work(item->data, nullptr);
    GSource* source = g_idle_source_new();
    g_source_set_callback(source, item->completion, item->data, nullptr);
    g_source_attach(source, item->context);
    g_source_unref(source);
    g_main_context_unref(item->context);
    delete item;
  }

  GMainContext* context_;
  GThreadPool* pool_;
};

#endif  // FLUTTER_SECURE_STORAGE_LINUX_KEYRING_WORKER_H_
