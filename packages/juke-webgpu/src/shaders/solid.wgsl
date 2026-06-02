// solid.wgsl — drum body, gold/neon rings, brackets, row dividers. WGSL twin of the MSL
// solid_vertex / solid_fragment. scene_common.wgsl (SceneUniforms + shade_surface) is
// prepended at module-build time. Interleaved SolidVertex: pos / color / emissive / normal
// / flags (stride 44), matching the Rust `SolidVertex`.

struct VsIn {
  @location(0) position: vec3<f32>,
  @location(1) color: vec3<f32>,
  @location(2) emissive: f32,
  @location(3) normal: vec3<f32>,
  @location(4) flags: f32,
};

struct VsOut {
  @builtin(position) position: vec4<f32>,
  @location(0) color: vec3<f32>,
  @location(1) emissive: f32,
  @location(2) world_pos: vec3<f32>,
  @location(3) world_normal: vec3<f32>,
  @location(4) flags: f32,
};

@vertex
fn vs_main(in: VsIn) -> VsOut {
  var out: VsOut;
  let wp = rotate_y(in.position, u.angle);
  let wn = rotate_y(in.normal, u.angle);
  out.position = project(wp);
  out.color = in.color;
  out.emissive = in.emissive;
  out.world_pos = wp;
  out.world_normal = wn;
  out.flags = in.flags;
  return out;
}

@fragment
fn fs_main(in: VsOut) -> @location(0) vec4<f32> {
  // `flags` carries metalness on the web side (MSL ignores it).
  let rgb = shade_surface_metal(in.color, in.world_pos, in.world_normal, in.emissive, in.flags);
  return vec4<f32>(tonemap_final(rgb), 1.0);
}
