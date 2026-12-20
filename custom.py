# TURNT custom SCons options. SConstruct reads this file for every scons
# invocation in this directory: editor builds, export templates, server builds.

# OpenXR + WebXR + mobile_vr. TURNT is desktop-only; no VR runtime ships.
disable_xr = "yes"

# CSG runtime nodes. TURNT loads brush geometry from TrenchBroom .map files via
# libturnt; CSGShape3D is never instantiated anywhere in the project.
module_csg_enabled = "no"

# GridMap. TURNT does not use grid-based level authoring.
module_gridmap_enabled = "no"

# Jolt Physics. TURNT moves the player through libturnt's own swept-AABB trace
# and runs on the Dummy 3D physics server; nothing steps or queries a physics
# world. Godot Physics stays: it is the default for projects that set none.
module_jolt_physics_enabled = "no"

# override.cfg. One beside the exported game can replace any project setting and
# autoload any script: slow motion and injected code with nothing in the demo to
# show for it. The client also sets disable_project_settings_override.template,
# which covers a template built without this.
disable_overrides = "yes"

# BC6H encoders. Both modules are editor-only by default, so an export template
# has no Image.COMPRESS_BPTC backend at all: the in-game map editor's bake hits
# ERR_UNAVAILABLE and ships an uncompressed RGBH atlas ~6x larger than an editor
# bake of the same map. betsy is the GPU encoder taken first (compress_with_gpu
# defaults true); cvtt is the CPU fallback.
betsy_export_templates = "yes"
cvtt_export_templates = "yes"
