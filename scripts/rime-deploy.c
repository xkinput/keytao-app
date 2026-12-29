// Minimal librime deployer/verifier for scripts/lib/prebuilt-schemes.mjs.
// Usage:
//   rime-deploy SHARED_DIR USER_DIR LOG_DIR [SCHEMA KEYS EXPECTED_CAND]
// Environment:
//   RIME_LIB      Path to librime shared library (required)
//   RIME_LUA_LIB  Optional path to separate librime-lua plugin library
//   DEPLOY        Set to "1" to run full maintenance deployment
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "rime_api.h"

static volatile int g_deploy_failed = 0;

static void on_notify(void* context, RimeSessionId session, const char* type, const char* value) {
  (void)context;
  (void)session;
  if (type && value && strcmp(type, "deploy") == 0) {
    fprintf(stderr, "[deploy] %s\n", value);
    fflush(stderr);
    if (strcmp(value, "failure") == 0) {
      g_deploy_failed = 1;
    }
  }
}

int main(int argc, char** argv) {
  if (argc != 4 && argc != 7) {
    fprintf(stderr, "usage: rime-deploy SHARED USER LOGDIR [SCHEMA KEYS EXPECTED]\n");
    return 2;
  }
  const char* lib_path = getenv("RIME_LIB");
  if (!lib_path || !*lib_path) {
    fprintf(stderr, "RIME_LIB is required\n");
    return 2;
  }
  void* lib = dlopen(lib_path, RTLD_NOW | RTLD_GLOBAL);
  if (!lib) {
    fprintf(stderr, "dlopen(%s): %s\n", lib_path, dlerror());
    return 3;
  }
  const char* lua_path = getenv("RIME_LUA_LIB");
  if (lua_path && *lua_path) {
    if (!dlopen(lua_path, RTLD_NOW | RTLD_GLOBAL)) {
      fprintf(stderr, "dlopen(%s): %s\n", lua_path, dlerror());
      return 3;
    }
  }
  RimeApi* (*get_api)(void) = (RimeApi* (*)(void))dlsym(lib, "rime_get_api");
  if (!get_api) {
    fprintf(stderr, "dlsym(rime_get_api) failed\n");
    return 3;
  }
  RimeApi* rime = get_api();
  if (!rime) {
    fprintf(stderr, "rime_get_api() returned NULL\n");
    return 3;
  }

  const char* modules[] = {"default", "lua", NULL};
  RIME_STRUCT(RimeTraits, traits);
  traits.shared_data_dir = argv[1];
  traits.user_data_dir = argv[2];
  traits.log_dir = argv[3];
  traits.min_log_level = 2;
  traits.distribution_name = "KeyTao";
  traits.distribution_code_name = "keytao";
  traits.distribution_version = "1.0.0";
  traits.app_name = "rime.keytao";
  traits.modules = modules;

  rime->setup(&traits);
  rime->set_notification_handler(on_notify, NULL);
  rime->initialize(&traits);

  const char* deploy_env = getenv("DEPLOY");
  if (deploy_env && strcmp(deploy_env, "1") == 0) {
    if (rime->start_maintenance(1)) {
      rime->join_maintenance_thread();
    }
  }

  int ok = !g_deploy_failed;
  if (ok && argc == 7) {
    const char* schema = argv[4];
    const char* keys = argv[5];
    const char* expected = argv[6];
    RimeSessionId session = rime->create_session();
    if (!rime->select_schema(session, schema)) {
      fprintf(stderr, "select_schema(%s) failed\n", schema);
      ok = 0;
    } else {
      for (const char* p = keys; *p; p++) {
        rime->process_key(session, (unsigned char)*p, 0);
      }
      RIME_STRUCT(RimeContext, ctx);
      int matched = 0;
      if (rime->get_context(session, &ctx)) {
        for (int i = 0; i < ctx.menu.num_candidates; i++) {
          if (ctx.menu.candidates[i].text &&
              strcmp(ctx.menu.candidates[i].text, expected) == 0) {
            matched = 1;
            break;
          }
        }
        if (!matched) {
          fprintf(stderr, "schema=%s keys=%s expected=%s got=[", schema, keys, expected);
          for (int i = 0; i < ctx.menu.num_candidates && i < 5; i++) {
            fprintf(stderr, "%s%s", i ? ", " : "", ctx.menu.candidates[i].text);
          }
          fprintf(stderr, "]\n");
        }
        rime->free_context(&ctx);
      }
      ok = matched;
    }
    rime->destroy_session(session);
  }

  rime->finalize();
  return ok ? 0 : 1;
}
