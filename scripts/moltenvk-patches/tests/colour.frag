#version 450
layout(location = 0) in vec4 shade;
layout(location = 0) out vec4 colour;
void main() { colour = vec4(max(shade.rgb, vec3(0.5)), 1.0); }
