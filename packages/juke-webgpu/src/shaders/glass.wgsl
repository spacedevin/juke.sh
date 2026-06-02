// glass.wgsl — translucent glass shell with Fresnel reflections.
// WGSL twin of MSL glass_fragment (using solid_vertex). scene_common.wgsl prepended.
// Shares SolidIn / SolidOut structs and the same vs_main as solid.wgsl — duplicated here
// since glass is a separate shader module.

struct SolidIn {
  @location(0) position: vec3<f32>,
  @location(1) color: vec3<f32>,
  @location(2) emissive: f32,
  @location(3) normal: vec3<f32>,
  @location(4) flags: f32,
};
struct SolidOut {
  @builtin(position) position: vec4<f32>,
  @location(0) color: vec3<f32>,
  @location(1) emissive: f32,
  @location(2) world_pos: vec3<f32>,
  @location(3) world_normal: vec3<f32>,
  @location(4) flags: f32,
};

@vertex
fn vs_main(in: SolidIn) -> SolidOut {
  var out: SolidOut;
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
fn fs_main(in: SolidOut) -> @location(0) vec4<f32> {
  let V = normalize(u.cam_pos.xyz - in.world_pos);
  let N = normalize(in.world_normal);
  let fresnel = pow(1.0 - max(dot(N, V), 0.0), 2.5);
  let base = mix(in.color, vec3<f32>(0.85, 0.92, 1.0), 0.35);
  var rgb = shade_surface_metal(base, in.world_pos, in.world_normal, 0.05, in.flags);
  rgb = rgb + env_reflection(N, V) * 1.6;
  rgb = rgb + vec3<f32>(0.5, 0.65, 0.85) * fresnel * 0.45;
  return vec4<f32>(tonemap_final(rgb), 0.18 + fresnel * 0.22);
}
