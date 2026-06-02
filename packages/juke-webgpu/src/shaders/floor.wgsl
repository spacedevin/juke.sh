// floor.wgsl — checkerboard floor with env reflections + drum shadow.
// WGSL twin of MSL floor_vertex / floor_fragment. scene_common.wgsl prepended.
// FloorVertex: pos(f32x3) uv(f32x2), stride 20.

struct FloorIn {
  @location(0) position: vec3<f32>,
  @location(1) uv: vec2<f32>,
};
struct FloorOut {
  @builtin(position) position: vec4<f32>,
  @location(0) uv: vec2<f32>,
  @location(1) world_pos: vec3<f32>,
};

@vertex
fn vs_main(in: FloorIn) -> FloorOut {
  var out: FloorOut;
  out.world_pos = in.position;
  out.position = project(in.position);
  out.uv = in.uv;
  return out;
}

@fragment
fn fs_main(in: FloorOut) -> @location(0) vec4<f32> {
  let cell = floor(in.uv);
  // checker: even sum → dark, odd sum → light (works for negative coords too).
  let checker = select(0.0, 1.0, fract((cell.x + cell.y) * 0.5 + 0.25) >= 0.5);
  // three-scene.js floor texture: dark #050505 + #e8e8e8 checker, material color 0xaaaaaa.
  var checker_rgb = mix(vec3<f32>(0.02, 0.02, 0.02), vec3<f32>(0.91, 0.91, 0.91), checker);
  checker_rgb = checker_rgb * vec3<f32>(0.667, 0.667, 0.667);   // color 0xaaaaaa
  let dist = length(in.world_pos.xz);
  let drum_shadow = smoothstep(u.drum_radius + 6.0, u.drum_radius + 1.5, dist);
  checker_rgb = checker_rgb * mix(1.0, 0.55, drum_shadow);
  // Floor is MeshStandardMaterial metalness 0.4.
  var rgb = shade_surface_metal(checker_rgb, in.world_pos, vec3<f32>(0.0, 1.0, 0.0), 0.0, 0.4);

  // Colored neon "pools" near the drum (three.js: the point lights + neon rings wash the
  // floor magenta/cyan around the base). Two glows centered where the point lights sit.
  let p1 = vec3<f32>(-25.0, -9.0, 25.0);    // cyan point light, projected to floor
  let p2 = vec3<f32>(25.0, -9.0, -25.0);    // magenta point light
  let d1 = length(in.world_pos - p1);
  let d2 = length(in.world_pos - p2);
  let pool1 = u.point_color1.xyz * u.neon_intensity * 0.5 / (1.0 + d1 * d1 * 0.02);
  let pool2 = u.point_color2.xyz * u.neon_intensity * 0.5 / (1.0 + d2 * d2 * 0.02);
  // Bright reflective wash right at the drum base from the neon rings reflecting down.
  let base_glow = smoothstep(u.drum_radius + 14.0, u.drum_radius, dist);
  let ring_refl = mix(u.neon_color1.xyz, u.neon_color2.xyz, 0.5) * u.neon_intensity * base_glow * 0.35;
  rgb = rgb + (pool1 + pool2 + ring_refl) * (1.0 - drum_shadow * 0.5);

  return vec4<f32>(tonemap_final(rgb), 1.0);
}
