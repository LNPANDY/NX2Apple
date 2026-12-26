#pragma once
#include <math.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    double width;
    double height;
} dm_stretch_size_t;

typedef struct {
    double x;
    double y;
} dm_stretch_point_t;

typedef struct {
    double sx;
    double sy;
} dm_stretch_scale_t;

static inline double dm_shell_parse_screen_aspect(const char *screen_aspect, dm_stretch_size_t container_size) {
    if (!screen_aspect || !*screen_aspect || strcmp(screen_aspect, "0") == 0) {
        return 16.0 / 9.0;
    }
    if (strcmp(screen_aspect, "auto") == 0 || strcmp(screen_aspect, "portrait-full") == 0) {
        if (container_size.width > 0.0 && container_size.height > 0.0) {
            double r = container_size.width / container_size.height;
            if (r >= 0.85 && r < 1.77) return r;
        }
        return 16.0 / 9.0;
    }
    char *end = NULL;
    double a = strtod(screen_aspect, &end);
    if (end != screen_aspect && end && *end == '\0' && isfinite(a) && a >= 0.85 && a < 1.77) {
        return a;
    }
    return 16.0 / 9.0;
}

static inline dm_stretch_scale_t dm_shell_picture_stretch_scale(
    dm_stretch_size_t target_bounds,
    dm_stretch_point_t target_center,
    dm_stretch_size_t container_size,
    bool stretch_enabled,
    bool custom_viewport,
    const char *screen_aspect
) {
    dm_stretch_scale_t identity = { 1.0, 1.0 };
    if (!stretch_enabled || custom_viewport) return identity;
    if (container_size.width <= container_size.height || container_size.height <= 0.0) return identity;
    if (target_bounds.width <= 0.0 || target_bounds.height <= 0.0) return identity;
    // Leave split / Duo half-open / off-center layouts alone so Stretch only covers centered fullscreen landscape play.
    if (fabs(target_center.x - container_size.width * 0.5) > 2.0 ||
        fabs(target_center.y - container_size.height * 0.5) > 2.0) {
        return identity;
    }
    if (target_bounds.width < container_size.width * 0.98 && target_bounds.height < container_size.height * 0.98) {
        return identity;
    }
    bool fills_container = (target_bounds.width >= container_size.width - 1.0 &&
                            target_bounds.height >= container_size.height - 1.0);
    double fw = target_bounds.width;
    double fh = target_bounds.height;
    if (fills_container) {
        // Older engines keep the Metal view full-screen and letterbox inside Metal. Modern engines under DM_SCREEN_ASPECT
        // can also fill a taller container directly, in which case the parsed aspect matches container_size and stays 1:1.
        double aspect = dm_shell_parse_screen_aspect(screen_aspect, container_size);
        fh = target_bounds.width / aspect;
        if (fh > target_bounds.height) {
            fh = target_bounds.height;
            fw = target_bounds.height * aspect;
        }
    }
    if (fw <= 0.0 || fh <= 0.0) return identity;
    double sx = container_size.width / fw;
    double sy = container_size.height / fh;
    if (!isfinite(sx) || !isfinite(sy) || sx < 0.99 || sy < 0.99 || sx > 4.0 || sy > 4.0) {
        return identity;
    }
    if (fabs(sx - 1.0) < 0.005 && fabs(sy - 1.0) < 0.005) return identity;
    dm_stretch_scale_t out = { sx, sy };
    return out;
}

static inline bool dm_shell_stretch_needs_relayout(
    bool has_active_stretch,
    dm_stretch_size_t target_bounds,
    dm_stretch_size_t container_size,
    dm_stretch_size_t applied_target_bounds,
    dm_stretch_size_t applied_container_size
) {
    if (!has_active_stretch) return false;
    if (fabs(container_size.width - applied_container_size.width) > 1.0 ||
        fabs(container_size.height - applied_container_size.height) > 1.0) {
        return true;
    }
    // Setting view.frame while view.transform is non-identity (such as front_ios.m viewDidLayoutSubviews assigning
    // gameClip.frame = layout.gameClip) shrinks bounds by 1/scale. Reset to Identity and relayout cleanly.
    if (fabs(target_bounds.width - applied_target_bounds.width) > 1.0 ||
        fabs(target_bounds.height - applied_target_bounds.height) > 1.0) {
        return true;
    }
    if (target_bounds.width > container_size.width + 1.0 ||
        target_bounds.height > container_size.height + 1.0) {
        return true;
    }
    return false;
}
