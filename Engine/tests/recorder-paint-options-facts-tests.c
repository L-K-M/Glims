/* Paint-option capture facts: private fade dynamics and gradient content. */
#include "engine-private.h"
#include "core/gimp.h"
#include "core/gimpcontainer.h"
#include "core/gimpcontext.h"
#include "core/gimpdata.h"
#include "core/gimpdatafactory.h"
#include "core/gimpdynamics.h"
#include "core/gimpgradient.h"
#include "core/core-enums.h"
#include "core/gimp-gradients.h"
#include "core/gimplayer.h"
#include "core/gimppaintinfo.h"
#include "core/gimpviewable.h"
#include "paint/gimppaintoptions.h"
#include <math.h>
#include <stdio.h>
#include <string.h>

static const GlimsEngineAPI *api;
static guint checks, failures;

#define CHECK(condition, title) do { \
  gboolean passed_ = (condition); \
  checks++; \
  printf ("%s %s\n", passed_ ? "ok  " : "FAIL", title); \
  fflush (stdout); \
  if (!passed_) failures++; \
} while (0)
#define NEED(condition, title) do { \
  if (!(condition)) { CHECK (false, title); return; } \
  CHECK (true, title); \
} while (0)

static const GlimsStrokePoint first_point = { 10.0, 10.0, 1.0, 0.0, 0.0, 0 };

static GlimsBrushSettings
fade_brush (gboolean pressure)
{
  GlimsBrushSettings brush = { .struct_size = sizeof brush,
    .tool = GLIMS_PAINT_PENCIL, .size = 4.0, .opacity = 1.0,
    .hardness = -1.0, .rate = -1.0, .flow = -1.0, .exposure = -1.0,
    .spacing = 0.25, .fade_steps = 20, .fade_target = GLIMS_FADE_TO_BACKGROUND,
    .fade_background_red = 0.0, .fade_background_green = 0.0,
    .fade_background_blue = 1.0, .pressure_size = pressure };
  return brush;
}

static gchar *
capture_fingerprint (GlimsEngine *engine, GlimsImageID image, GlimsItemID layer,
                     const GlimsBrushSettings *brush,
                     GlimsStrokeCaptureFacts *out_facts)
{
  GlimsStrokeCaptureFacts facts = { .struct_size = sizeof facts };
  GlimsStrokeID stroke = 0;
  gchar *fingerprint = NULL;
  char *error = NULL;
  GlimsStatus status = api->stroke_begin_with_capture_facts (engine, image, layer, 0, brush,
                                                             &first_point, NULL, &stroke,
                                                             &facts, &error);
  g_free (error);
  if (status == GLIMS_STATUS_OK && stroke && facts.fingerprint)
    {
      fingerprint = g_strdup (facts.fingerprint);
      api->stroke_end (engine, stroke);
      if (out_facts)
        {
          *out_facts = facts;
          facts.brush_name = NULL;
          facts.brush_collection = NULL;
          facts.fingerprint = NULL;
        }
    }
  g_free (facts.brush_name);
  g_free (facts.brush_collection);
  g_free (facts.fingerprint);
  return fingerprint;
}

static gboolean
install_pressure_dynamics (GlimsEngine *engine, GimpDynamics **saved)
{
  GimpContainer *factory = gimp_data_factory_get_container (engine->gimp->dynamics_factory);
  GimpObject *stock = gimp_container_get_child_by_name (factory, "Pressure Size");
  GimpDynamics *probe;
  gboolean pressure = FALSE;
  if (! GIMP_IS_DYNAMICS (stock))
    return FALSE;
  probe = GIMP_DYNAMICS (gimp_data_duplicate (GIMP_DATA (stock)));
  if (! probe)
    return FALSE;
  g_object_get (gimp_dynamics_get_output (probe, GIMP_DYNAMICS_OUTPUT_SIZE),
                "use-pressure", &pressure, NULL);
  if (! pressure)
    {
      g_clear_object (&probe);
      return FALSE;
    }
  *saved = gimp_context_get_dynamics (gimp_get_user_context (engine->gimp));
  if (*saved)
    g_object_ref (*saved);
  gimp_context_define_property (gimp_get_user_context (engine->gimp),
                                GIMP_CONTEXT_PROP_DYNAMICS, TRUE);
  gimp_context_set_dynamics (gimp_get_user_context (engine->gimp), probe);
  g_clear_object (&probe);
  return TRUE;
}

static void
restore_dynamics (GlimsEngine *engine, GimpDynamics *saved)
{
  if (! engine)
    return;
  gimp_context_define_property (gimp_get_user_context (engine->gimp),
                                GIMP_CONTEXT_PROP_DYNAMICS, TRUE);
  gimp_context_set_dynamics (gimp_get_user_context (engine->gimp), saved);
  g_clear_object (&saved);
}

static void
save_gradient (GimpContext *context, GimpGradient **saved)
{
  g_clear_object (saved);
  if (context)
    {
      GimpGradient *gradient = gimp_context_get_gradient (context);
      if (gradient)
        *saved = g_object_ref (gradient);
    }
}

static void
restore_gradient (GimpContext *context, GimpGradient *saved)
{
  if (! context)
    return;
  gimp_context_define_property (context, GIMP_CONTEXT_PROP_GRADIENT, TRUE);
  gimp_context_set_gradient (context, saved);
  g_clear_object (&saved);
}

static GimpGradient *
make_gradient (GimpContext *context, const gchar *name,
               double red, double green, double blue)
{
  GimpGradient *gradient = GIMP_GRADIENT (gimp_gradient_new (context, name));
  GimpGradientSegment *segment;
  GeglColor *color;
  if (! gradient)
    return NULL;
  segment = gradient->segments;
  if (! segment || segment->next)
    {
      g_object_unref (gradient);
      return NULL;
    }
  color = gegl_color_new (NULL);
  gegl_color_set_rgba_with_space (color, red, green, blue, 1.0, NULL);
  g_clear_object (&segment->left_color);
  segment->left_color = color;
  color = gegl_color_new (NULL);
  gegl_color_set_rgba_with_space (color, 1.0 - red, 1.0 - green, 1.0 - blue, 1.0, NULL);
  g_clear_object (&segment->right_color);
  segment->right_color = color;
  segment->left = 0.0;
  segment->middle = 0.5;
  segment->right = 1.0;
  segment->type = GIMP_GRADIENT_SEGMENT_LINEAR;
  segment->color = GIMP_GRADIENT_SEGMENT_RGB;
  segment->left_color_type = GIMP_GRADIENT_COLOR_FIXED;
  segment->right_color_type = GIMP_GRADIENT_COLOR_FIXED;
  return gradient;
}

static void
fade_capture_case (GlimsEngine *engine)
{
  GlimsImageID image = 0;
  GlimsItemID layer = 0;
  GlimsBrushSettings brush = fade_brush (TRUE);
  GimpDynamics *saved = NULL;
  GimpContext *context = gimp_get_user_context (engine->gimp);
  GlimsImageID replay = 0;
  GlimsItemID replay_layer = 0;
  GimpGradient *saved_gradient = NULL;
  save_gradient (context, &saved_gradient);
  gchar *fingerprint = NULL, *stable = NULL;
  GlimsStrokeCaptureFacts facts = { .struct_size = sizeof facts };
  GlimsStrokeCaptureFacts captured = { .struct_size = sizeof captured };
  GlimsStrokeID stroke = 0;
  GlimsLayerInfo row;
  int32_t count = 0;

  gboolean installed = install_pressure_dynamics (engine, &saved);
  CHECK (installed,
         "the stock pressure-size dynamics are available for the fade probe");
  if (! installed)
    {
      restore_dynamics (engine, NULL);
      restore_gradient (context, saved_gradient);
      return;
    }
  CHECK (api->image_new (engine, 48, 16, &image, NULL) == GLIMS_STATUS_OK && image,
         "the fade capture image exists");
  if (! image)
    goto cleanup;
  CHECK (api->image_layers (engine, image, &row, 1, &count) == GLIMS_STATUS_OK && count == 1,
         "the fade capture image has one layer");
  layer = row.id;
  {
    GimpGradient *gradient = make_gradient (context, "Glims fade replay probe",
                                            0.0, 0.0, 1.0);
    CHECK (gradient != NULL, "a private fade-to-background gradient exists");
    if (gradient)
      {
        gimp_context_define_property (context, GIMP_CONTEXT_PROP_GRADIENT, TRUE);
        gimp_context_set_gradient (context, gradient);
        g_clear_object (&gradient);
      }
  }
  fingerprint = capture_fingerprint (engine, image, layer, &brush, &captured);
  CHECK (fingerprint != NULL,
         "a fade stroke with ordinary pressure-size dynamics captures facts");
  stable = capture_fingerprint (engine, image, layer, &brush, NULL);
  CHECK (stable && fingerprint && ! strcmp (fingerprint, stable),
         "the same fade setup captures a stable fingerprint");
  CHECK (api->image_new (engine, 48, 16, &replay, NULL) == GLIMS_STATUS_OK && replay &&
         api->image_layers (engine, replay, &row, 1, &count) == GLIMS_STATUS_OK && count == 1,
         "the fade replay image exists");
  replay_layer = row.id;
  if (replay)
    {
      GlimsResourceID resource = 0;
      GlimsStatus status;
      GlimsStatus resolve = api->resource_resolve (engine, GLIMS_RESOURCE_BRUSH,
                                                   captured.brush_name,
                                                   captured.brush_collection,
                                                   captured.brush_internal,
                                                   &resource, NULL);
      CHECK (resolve == GLIMS_STATUS_OK && resource,
             "the captured fade brush identity resolves for replay");
      if (resolve != GLIMS_STATUS_OK || ! resource)
        goto cleanup;
      status = api->stroke_begin_with_capture_facts (engine, replay, replay_layer,
                                                     resource, &brush, &first_point,
                                                     fingerprint, &stroke,
                                                     &facts, NULL);
      CHECK (status == GLIMS_STATUS_OK && stroke && facts.fingerprint &&
             ! strcmp (facts.fingerprint, fingerprint),
             "the captured fade fingerprint is accepted for replay");
      if (stroke)
        api->stroke_end (engine, stroke);
      g_free (facts.brush_name);
      g_free (facts.brush_collection);
      g_free (facts.fingerprint);
    }
cleanup:
  if (replay) api->image_close (engine, replay);
  g_free (captured.brush_name);
  g_free (captured.brush_collection);
  g_free (captured.fingerprint);
  g_free (fingerprint);
  g_free (stable);
  api->image_close (engine, image);
  restore_dynamics (engine, saved);
  restore_gradient (context, saved_gradient);
}

static void
gradient_fingerprint_case (GlimsEngine *engine)
{
  GlimsImageID image = 0;
  GlimsItemID layer = 0;
  GlimsBrushSettings brush = fade_brush (FALSE);
  GimpDynamics *saved = NULL;
  GimpGradient *gradient = NULL;
  GimpContext *context = gimp_get_user_context (engine->gimp);
  GimpGradient *saved_gradient = NULL;
  gboolean installed;
  save_gradient (context, &saved_gradient);
  gchar *fingerprint = NULL;
  GlimsLayerInfo row;
  int32_t count = 0;

  installed = install_pressure_dynamics (engine, &saved);
  CHECK (installed,
         "the gradient probe has the stock pressure-size dynamics");
  if (! installed)
    {
      restore_dynamics (engine, NULL);
      restore_gradient (context, saved_gradient);
      return;
    }
  CHECK (api->image_new (engine, 48, 16, &image, NULL) == GLIMS_STATUS_OK && image &&
         api->image_layers (engine, image, &row, 1, &count) == GLIMS_STATUS_OK && count == 1,
         "the fade-to-background capture image exists");
  layer = row.id;
  if (! image)
    {
      restore_dynamics (engine, saved);
      goto cleanup;
    }
  gradient = make_gradient (context, "Glims fingerprint probe", 0.0, 0.0, 1.0);
  CHECK (gradient != NULL, "a private fade-to-background gradient is available");
  if (gradient)
    {
      gimp_context_define_property (context, GIMP_CONTEXT_PROP_GRADIENT, TRUE);
      gimp_context_set_gradient (context, gradient);
      fingerprint = capture_fingerprint (engine, image, layer, &brush, NULL);
      CHECK (fingerprint != NULL,
             "a fade-to-background stroke captures with the applied FG/BG gradient");
      g_free (fingerprint);
    }
  api->image_close (engine, image);
  g_clear_object (&gradient);
cleanup:
  restore_dynamics (engine, saved);
  restore_gradient (context, saved_gradient);
}

int main (int argc, char **argv)
{
  GlimsEngineConfig config = { .struct_size = sizeof config };
  GlimsEngine *engine = NULL;
  gchar *error = NULL;
  gchar *user, *cache;

  if (argc != 2)
    return 2;
  api = glims_engine_get_api (GLIMS_ENGINE_API_VERSION);
  if (! api)
    return 2;
  user = g_build_filename (argv[1], "user", NULL);
  cache = g_build_filename (argv[1], "cache", NULL);
  config.user_directory = user;
  config.cache_directory = cache;
  if (api->start (&config, &engine, &error) != GLIMS_STATUS_OK)
    {
      fprintf (stderr, "%s\n", error ? error : "native startup failed");
      g_free (error);
      g_free (user);
      g_free (cache);
      return 2;
    }
  fade_capture_case (engine);
  gradient_fingerprint_case (engine);
  api->stop (engine);
  g_free (user);
  g_free (cache);
  printf ("%s: %u paint-option capture checks, %u failures\n",
          failures ? "FAILED" : "PASSED", checks, failures);
  return failures != 0;
}
