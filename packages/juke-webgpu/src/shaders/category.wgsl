// category.wgsl — bottom-rim category labels (JAZZ, COUNTRY, ROCK & ROLL, ...).
// One textured quad per column sampling a stacked atlas (CAT_N rows). Teal bars with white
// text, self-illuminated (emissive 0.35) per three-scene.js catMat. scene_common prepended.
// Vertex layout shared with cards (stride 48): pos uv slot_index local_uv is_empty normal.

@group(0) @binding(1) var cat_sm: sampler;
@group(0) @binding(2) var cat_atlas: texture_2d<f32>;

struct CatIn {
  @location(0) position: vec3<f32>,
  @location(1) uv: vec2<f32>,
  @location(2) slot_index: f32,
  @location(3) local_uv: vec2<f32>,
  @location(4) is_empty: f32,
  @location(5) normal: vec3<f32>,
};
struct CatOut {
  @builtin(position) position: vec4<f32>,
  @location(0) uv: vec2<f32>,
  @location(1) world_pos: vec3<f32>,
  @location(2) world_normal: vec3<f32>,
};

@vertex
fn vs_main(in: CatIn) -> CatOut {
  var out: CatOut;
  let wp = rotate_y(in.position, u.angle);
  out.position = project(wp);
  out.uv = in.uv;
  out.world_pos = wp;
  out.world_normal = rotate_y(in.normal, u.angle);
  return out;
}

@fragment
fn fs_main(in: CatOut) -> @location(0) vec4<f32> {
  let c = textureSample(cat_atlas, cat_sm, in.uv);
  // emissive 0.35 (warm glow), metalness 0.1 — matches three.js catMat.
  let rgb = shade_surface_metal(c.rgb, in.world_pos, in.world_normal, 0.35, 0.1);
  return vec4<f32>(tonemap_final(rgb), c.a);
}
