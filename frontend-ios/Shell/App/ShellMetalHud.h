#pragma once
#include <ctype.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

// Tri-state value parser for DM_METAL_HUD:
//   -1: unset (NULL)
//    0: explicitly off ("0", "", "false", etc.)
//    1: explicitly on (non-zero integer, or "true"/"yes"/"on")
static inline int dm_shell_hud_value_state(const char *val) {
    if (!val) return -1;
    while (*val == ' ' || *val == '\t' || *val == '\r' || *val == '\n') val++;
    const char *end = val + strlen(val);
    while (end > val && (end[-1] == ' ' || end[-1] == '\t' || end[-1] == '\r' || end[-1] == '\n')) end--;
    size_t n = (size_t)(end - val);
    if (n == 0) return 0;
    char buf[32];
    if (n >= sizeof(buf)) n = sizeof(buf) - 1;
    memcpy(buf, val, n);
    buf[n] = '\0';
    if (atoi(buf) != 0) return 1;
    for (size_t i = 0; i < n; i++) buf[i] = (char)tolower((unsigned char)buf[i]);
    if (strcmp(buf, "true") == 0 || strcmp(buf, "yes") == 0 || strcmp(buf, "on") == 0) return 1;
    return 0;
}

// Parse DM_METAL_HUD from an env.txt file matching EngineLaunchPlan.parseEnvFile:
// trims each line, ignores blank and '#' comment lines, matches exact "DM_METAL_HUD=",
// and honors the first matching entry in the file. Returns -1 if absent, 0 if off, 1 if on.
static inline int dm_shell_env_text_metal_hud(const char *text) {
    if (!text) return -1;
    const char *const prefix = "DM_METAL_HUD=";
    const size_t prefix_len = 13;
    const char *p = text;
    while (*p) {
        const char *line = p;
        while (*p && *p != '\n' && *p != '\r') p++;
        const char *end = p;
        while (*p == '\r' || *p == '\n') p++;

        while (line < end && (*line == ' ' || *line == '\t')) line++;
        while (end > line && (end[-1] == ' ' || end[-1] == '\t')) end--;
        size_t len = (size_t)(end - line);
        if (len == 0 || *line == '#') continue;
        if (len >= prefix_len && memcmp(line, prefix, prefix_len) == 0) {
            size_t vlen = len - prefix_len;
            char val[64];
            if (vlen >= sizeof(val)) vlen = sizeof(val) - 1;
            memcpy(val, line + prefix_len, vlen);
            val[vlen] = '\0';
            return dm_shell_hud_value_state(val);
        }
    }
    return -1;
}

// Effective DM_METAL_HUD state for one game, matching EngineLaunchPlan priority:
//   per-game saved pref > per-game env.txt > shell default > Documents/env.txt > framework dm/env.txt
static inline int dm_shell_effective_hud_state(
    int game_pref,
    int game_env,
    int shell_default,
    int shared_env,
    int framework_env
) {
    if (game_pref != -1) return game_pref ? 1 : 0;
    if (game_env != -1) return game_env ? 1 : 0;
    if (shell_default != -1) return shell_default ? 1 : 0;
    if (shared_env != -1) return shared_env ? 1 : 0;
    if (framework_env != -1) return framework_env ? 1 : 0;
    return 0;
}

// Extract the title ID from "DmGame<TID>.framework" safely.
static inline bool dm_shell_extract_framework_title_id(const char *name, char *out, size_t out_cap) {
    if (!name || !out || out_cap == 0) return false;
    const char *const prefix = "DmGame";
    const char *const suffix = ".framework";
    const size_t prefix_len = 6;
    const size_t suffix_len = 10;
    size_t len = strlen(name);
    if (len <= prefix_len + suffix_len) return false;
    if (memcmp(name, prefix, prefix_len) != 0) return false;
    if (memcmp(name + (len - suffix_len), suffix, suffix_len) != 0) return false;
    size_t tid_len = len - prefix_len - suffix_len;
    if (tid_len == 0 || tid_len >= out_cap) return false;
    memcpy(out, name + prefix_len, tid_len);
    out[tid_len] = '\0';
    return true;
}
