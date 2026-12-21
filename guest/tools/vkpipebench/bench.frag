#version 450
// A fragment shader of game-like size. SEED is a specialization constant:
// every pipeline gets its own value, so the driver compiles each one anew
// and no shader cache on the host can answer for it.
layout(constant_id = 0) const int SEED = 1;
layout(location = 0) in vec2 uv;
layout(location = 0) out vec4 color;
layout(set = 0, binding = 0) uniform sampler2D tex[4];
float hash(vec2 p) { return fract(sin(dot(p, vec2(12.9898, 78.233)) + float(SEED)) * 43758.5453); }
vec3 shade(vec2 p, int k) {
    vec3 n = normalize(vec3(hash(p) - 0.5, hash(p.yx) - 0.5, 1.0));
    vec3 l = normalize(vec3(sin(float(k + SEED)), cos(float(k)), 0.7));
    float d = max(dot(n, l), 0.0);
    float s = pow(max(dot(reflect(-l, n), vec3(0, 0, 1)), 0.0), 16.0 + float(SEED % 7));
    return vec3(d) + s * texture(tex[k & 3], p * float(k + 1)).rgb;
}
void main() {
    vec3 c = vec3(0.0);
    for (int k = 0; k < 12; k++) {
        vec2 q = uv + vec2(float(k) * 0.013, float(SEED % 13) * 0.007);
        c += shade(q, k) * (1.0 / float(k + 1));
        if ((SEED + k) % 5 == 0)
            c = c.zxy * 0.9 + vec3(hash(q * 3.0)) * 0.1;
    }
    color = vec4(c / (1.0 + c), 1.0);
}
