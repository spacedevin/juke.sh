// scene_common.wgsl — shared WGSL contract, string-prepended to every drum shader.
// Proper Cook-Torrance PBR (GGX / Smith / Schlick) — the actual BRDF three.js
// MeshStandardMaterial uses — driven by metalness (from the vertex `flags` channel) and a
// roughness derived from it. Plus NeutralToneMapping. The SceneUniforms layout is
// byte-identical to lights.tish:packScene (f32[96]); do not reorder.

struct SceneUniforms {
  angle: f32, aspect: f32, proj_f: f32, active_slot: f32,
  lighting: f32, time: f32, neon_intensity: f32, show_categories: f32,
  zoom_display: f32, neon_emissive: f32, floor_y: f32, depth_near: f32,
  depth_far: f32, drum_radius: f32, active_theta: f32, tracker_mask: f32,
  camera_az: f32, hemi_i: f32, dir_i: f32, amb_i: f32,
  cam_i: f32, fill_white_i: f32, fill_amber_i: f32, fill_pink_i: f32,
  fill_front_i: f32, _pad0: f32, _pad1: f32, _pad2: f32,
  cam_pos: vec4<f32>, amb_color: vec4<f32>, cam_light_color: vec4<f32>,
  point_color1: vec4<f32>, point_color2: vec4<f32>, neon_color1: vec4<f32>, neon_color2: vec4<f32>,
  local_led1: vec4<f32>, local_led2: vec4<f32>, led_color: vec4<f32>,
  active_accent: vec4<f32>, active_bg: vec4<f32>, active_alt: vec4<f32>,
  tracker0: vec4<f32>, tracker1: vec4<f32>, tracker2: vec4<f32>, tracker3: vec4<f32>,
};
@group(0) @binding(0) var<uniform> u: SceneUniforms;

const PI: f32 = 3.14159265359;

fn rotate_y(p: vec3<f32>, a: f32) -> vec3<f32> {
  let c = cos(a); let s = sin(a);
  return vec3<f32>(c * p.x + s * p.z, p.y, -s * p.x + c * p.z);
}

// Manual view + perspective divide (no matrices). Metal & WebGPU NDC match (z∈[0,1], y-up).
fn project(p: vec3<f32>) -> vec4<f32> {
  let cam = u.cam_pos.xyz;
  let forward = normalize(-cam);
  let right = normalize(cross(forward, vec3<f32>(0.0, 1.0, 0.0)));
  let up = cross(right, forward);
  let rel = p - cam;
  let eye_z = dot(rel, forward);
  if (eye_z <= u.depth_near) { return vec4<f32>(0.0, 0.0, 2.0, 1.0); }
  let ndc = vec2<f32>(dot(rel, right) * u.proj_f / u.aspect, dot(rel, up) * u.proj_f) / eye_z;
  let depth = (eye_z - u.depth_near) / (u.depth_far - u.depth_near);
  return vec4<f32>(ndc, min(depth, 0.9999), 1.0);
}

// THREE.NeutralToneMapping (Khronos PBR-Neutral) + exposure 1.3, applied per fragment.
fn neutral_tonemap(color_in: vec3<f32>) -> vec3<f32> {
  let StartCompression = 0.8 - 0.04;
  let Desaturation = 0.15;
  var color = color_in;
  let x = min(color.r, min(color.g, color.b));
  var offset = 0.04;
  if (x < 0.08) { offset = x - 6.25 * x * x; }
  color = color - vec3<f32>(offset);
  let peak = max(color.r, max(color.g, color.b));
  if (peak < StartCompression) { return color; }
  let d = 1.0 - StartCompression;
  let newPeak = 1.0 - d * d / (peak + d - StartCompression);
  color = color * (newPeak / peak);
  let g = 1.0 - 1.0 / (Desaturation * (peak - newPeak) + 1.0);
  return mix(color, vec3<f32>(newPeak), g);
}
fn tonemap_final(rgb: vec3<f32>) -> vec3<f32> { return neutral_tonemap(rgb * 1.3); }

// ─── PBR BRDF (Cook-Torrance) ────────────────────────────────────────────────
fn distributionGGX(NdotH: f32, rough: f32) -> f32 {
  let a = rough * rough;
  let a2 = a * a;
  let d = NdotH * NdotH * (a2 - 1.0) + 1.0;
  return a2 / max(PI * d * d, 1e-7);
}
fn geometrySchlick(NdotV: f32, k: f32) -> f32 {
  return NdotV / (NdotV * (1.0 - k) + k);
}
fn geometrySmith(NdotV: f32, NdotL: f32, rough: f32) -> f32 {
  let r = rough + 1.0;
  let k = (r * r) / 8.0;
  return geometrySchlick(NdotV, k) * geometrySchlick(NdotL, k);
}
fn fresnelSchlick(cosT: f32, F0: vec3<f32>) -> vec3<f32> {
  return F0 + (vec3<f32>(1.0) - F0) * pow(clamp(1.0 - cosT, 0.0, 1.0), 5.0);
}
fn fresnelRough(cosT: f32, F0: vec3<f32>, rough: f32) -> vec3<f32> {
  let inv = vec3<f32>(max(1.0 - rough, F0.x), max(1.0 - rough, F0.y), max(1.0 - rough, F0.z));
  return F0 + (inv - F0) * pow(clamp(1.0 - cosT, 0.0, 1.0), 5.0);
}
// Karis split-sum env BRDF approximation (no LUT).
fn envBRDFApprox(F0: vec3<f32>, rough: f32, NdotV: f32) -> vec3<f32> {
  let c0 = vec4<f32>(-1.0, -0.0275, -0.572, 0.022);
  let c1 = vec4<f32>(1.0, 0.0425, 1.04, -0.04);
  let r = rough * c0 + c1;
  let a004 = min(r.x * r.x, exp2(-9.28 * NdotV)) * r.x + r.y;
  let ab = vec2<f32>(-1.04, 1.04) * a004 + vec2<f32>(r.z, r.w);
  return F0 * ab.x + vec3<f32>(ab.y);
}

// One analytical light → Cook-Torrance specular + Lambert diffuse contribution.
fn brdf_light(N: vec3<f32>, V: vec3<f32>, L: vec3<f32>, radiance: vec3<f32>,
              albedo: vec3<f32>, metal: f32, rough: f32, F0: vec3<f32>) -> vec3<f32> {
  let H = normalize(V + L);
  let NdotL = max(dot(N, L), 0.0);
  if (NdotL <= 0.0) { return vec3<f32>(0.0); }
  let NdotV = max(dot(N, V), 1e-4);
  let NdotH = max(dot(N, H), 0.0);
  let HdotV = max(dot(H, V), 0.0);
  let D = distributionGGX(NdotH, rough);
  let G = geometrySmith(NdotV, NdotL, rough);
  let F = fresnelSchlick(HdotV, F0);
  let spec = (D * G * F) / max(4.0 * NdotV * NdotL, 1e-4);
  let kD = (vec3<f32>(1.0) - F) * (1.0 - metal);
  return (kD * albedo + spec) * radiance * NdotL;
}

// Procedural environment — DARK base (three.js envmap #050203) + colored streaks. Reflected
// by metals; metal brightness comes from the lights, the env adds colored reflection bands.
fn env_specular(R: vec3<f32>) -> vec3<f32> {
  var env = vec3<f32>(0.025, 0.018, 0.03);
  env = env + u.neon_color1.xyz * pow(max(R.y, 0.0), 1.5) * 0.9;
  env = env + u.neon_color2.xyz * pow(max(-R.y, 0.0), 1.5) * 0.9;
  let ang = atan2(R.z, R.x);
  env = env + u.neon_color1.xyz * pow(max(sin(ang * 2.0), 0.0), 8.0) * 0.6;
  env = env + u.neon_color2.xyz * pow(max(cos(ang * 3.0), 0.0), 10.0) * 0.5;
  env = env + vec3<f32>(1.0, 0.82, 0.45) * pow(max(sin(ang * 4.0 + 0.5), 0.0), 12.0) * 0.6;
  env = env + vec3<f32>(1.0) * pow(max(cos(ang * 6.0), 0.0), 28.0) * 0.7;
  env = env + vec3<f32>(0.45, 0.42, 0.5) * pow(1.0 - abs(R.y), 4.0) * 0.4;
  return env;
}

// Hemisphere + ambient diffuse irradiance (the soft fill that lights the whole scene).
fn env_irradiance(N: vec3<f32>) -> vec3<f32> {
  let up = N.y * 0.5 + 0.5;
  var irr = mix(vec3<f32>(0.2, 0.2, 0.2), vec3<f32>(1.0, 1.0, 1.0), up) * u.hemi_i; // HemisphereLight
  irr = irr + u.amb_color.xyz * u.amb_i;                                            // AmbientLight
  irr = irr + u.neon_color1.xyz * max(N.y, 0.0) * u.neon_intensity * 0.04;
  irr = irr + u.neon_color2.xyz * max(-N.y, 0.0) * u.neon_intensity * 0.04;
  return irr;
}

fn point_atten(d: f32, range: f32) -> f32 {
  var f = 1.0 / max(d * d, 0.01);
  let ratio = d / range;
  let r4 = ratio * ratio * ratio * ratio;
  f = f * pow(clamp(1.0 - r4, 0.0, 1.0), 2.0);
  return f;
}

// Full PBR shade. `flags`/metal_in selects metalness; roughness is derived from it.
fn shade_surface_metal(base: vec3<f32>, world_pos: vec3<f32>, world_normal: vec3<f32>, emissive: f32, metal_in: f32) -> vec3<f32> {
  let N = normalize(world_normal);
  let V = normalize(u.cam_pos.xyz - world_pos);
  let NdotV = max(dot(N, V), 1e-4);
  let Ll = u.lighting;

  let is_neon = step(1.5, emissive);
  let metal = metal_in * (1.0 - is_neon);
  // Roughness from metalness: polished metals smooth, cards/dielectrics rough.
  let rough = clamp(mix(0.75, 0.14, metal), 0.05, 1.0);
  let F0 = mix(vec3<f32>(0.04), base, metal);
  let albedo = base;

  var Lo = vec3<f32>(0.0);
  let az = u.camera_az;

  // DirectionalLight 0xffeedd orbiting az.
  Lo = Lo + brdf_light(N, V, normalize(vec3<f32>(sin(az) * 100.0, 100.0, cos(az) * 100.0)),
    vec3<f32>(1.0, 0.933, 0.867) * u.dir_i, albedo, metal, rough, F0);
  // fillWhite (0,30,50).
  Lo = Lo + brdf_light(N, V, normalize(vec3<f32>(0.0, 30.0, 50.0)),
    vec3<f32>(1.0) * u.fill_white_i, albedo, metal, rough, F0);
  // fillAmber 0xffaa55 (-40,20,20).
  Lo = Lo + brdf_light(N, V, normalize(vec3<f32>(-40.0, 20.0, 20.0)),
    vec3<f32>(1.0, 0.667, 0.333) * u.fill_amber_i, albedo, metal, rough, F0);
  // fillPink 0xff66cc (40,20,20).
  Lo = Lo + brdf_light(N, V, normalize(vec3<f32>(40.0, 20.0, 20.0)),
    vec3<f32>(1.0, 0.4, 0.8) * u.fill_pink_i, albedo, metal, rough, F0);
  // fillFrontAmber orbiting az+PI/2.5.
  let azo = az + 1.2566370614359172;
  Lo = Lo + brdf_light(N, V, normalize(vec3<f32>(sin(azo) * 35.0, 22.0, cos(azo) * 35.0)),
    vec3<f32>(1.0, 0.667, 0.333) * u.fill_front_i, albedo, metal, rough, F0);
  // cameraLight (offset right of camera).
  {
    let to_t = -u.cam_pos.xyz;
    let fwd = normalize(to_t);
    let right = normalize(cross(fwd, vec3<f32>(0.0, 1.0, 0.0)));
    let lp = u.cam_pos.xyz + right * length(to_t) * 0.6;
    Lo = Lo + brdf_light(N, V, normalize(lp - world_pos), u.cam_light_color.xyz * u.cam_i, albedo, metal, rough, F0);
  }
  // PointLight1 cyan (-25,10,25), PointLight2 magenta (25,-10,-25), range 80.
  {
    let tl = vec3<f32>(-25.0, 10.0, 25.0) - world_pos; let d = length(tl);
    Lo = Lo + brdf_light(N, V, tl / max(d, 1e-4), u.point_color1.xyz * u.neon_intensity * point_atten(d, 80.0), albedo, metal, rough, F0);
  }
  {
    let tl = vec3<f32>(25.0, -10.0, -25.0) - world_pos; let d = length(tl);
    Lo = Lo + brdf_light(N, V, tl / max(d, 1e-4), u.point_color2.xyz * u.neon_intensity * point_atten(d, 80.0), albedo, metal, rough, F0);
  }
  // Active-card local LEDs (warm).
  if (u.local_led1.w > 0.001) {
    let tl = u.local_led1.xyz - world_pos; let d = length(tl);
    Lo = Lo + brdf_light(N, V, tl / max(d, 1e-4), u.led_color.xyz * u.local_led1.w * point_atten(d, 15.0), albedo, metal, rough, F0);
  }
  if (u.local_led2.w > 0.001) {
    let tl = u.local_led2.xyz - world_pos; let d = length(tl);
    Lo = Lo + brdf_light(N, V, tl / max(d, 1e-4), u.led_color.xyz * u.local_led2.w * point_atten(d, 15.0), albedo, metal, rough, F0);
  }
  // Tracker LEDs (orbiting, active only).
  if (u.tracker_mask > 0.5) {
    let ts = array<vec4<f32>, 4>(u.tracker0, u.tracker1, u.tracker2, u.tracker3);
    for (var i = 0; i < 4; i = i + 1) {
      let tr = ts[i];
      let tl = tr.xyz - world_pos; let d = length(tl);
      Lo = Lo + brdf_light(N, V, tl / max(d, 1e-4), u.led_color.xyz * tr.w * point_atten(d, 4.0), albedo, metal, rough, F0);
    }
  }

  // ── Ambient / IBL ──
  let irradiance = env_irradiance(N);
  let kD = (vec3<f32>(1.0) - fresnelRough(NdotV, F0, rough)) * (1.0 - metal);
  let diffuseIBL = irradiance * albedo * kD;
  let R = reflect(-V, N);
  let specIBL = env_specular(R) * envBRDFApprox(F0, rough, NdotV);
  let ambient = diffuseIBL + specIBL;

  var color = Lo + ambient;

  // Emissive (neon rings glow; faint glow elsewhere via emissive flag).
  if (emissive > 1.5) {
    let neon_c = mix(u.neon_color1.xyz, u.neon_color2.xyz, step(0.0, world_pos.y));
    color = neon_c * (0.6 + emissive * u.neon_intensity * 0.18);
  } else if (emissive > 0.01) {
    color = color + base * emissive * u.neon_emissive * 0.3;
  }

  // Active-card accent pulse.
  if (u.active_slot >= 0.0 && Ll > 0.25) {
    let cycle = (sin(u.time * 1.5) + 1.0) * 0.5;
    let accent_mix = mix(u.active_accent.xyz, u.active_bg.xyz, cycle);
    color = mix(color, color * accent_mix * 1.35, Ll * 0.30);
  }

  return color;  // linear; fragment shaders apply tonemap_final()
}

fn shade_surface(base: vec3<f32>, world_pos: vec3<f32>, world_normal: vec3<f32>, emissive: f32) -> vec3<f32> {
  return shade_surface_metal(base, world_pos, world_normal, emissive, 0.0);
}

// Back-compat: a couple of shaders (glass/floor) still call env_reflection().
fn env_reflection(N: vec3<f32>, V: vec3<f32>) -> vec3<f32> {
  let R = reflect(-V, N);
  let fresnel = pow(1.0 - max(dot(N, V), 0.0), 3.0);
  return env_specular(R) * fresnel;
}
