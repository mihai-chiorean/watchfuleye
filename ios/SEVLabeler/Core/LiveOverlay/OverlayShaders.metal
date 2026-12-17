#include <metal_stdlib>
using namespace metal;

struct OverlayVertex {
  float2 position;
  float4 color;
};

struct OverlayVertexOut {
  float4 position [[position]];
  float4 color;
};

vertex OverlayVertexOut overlayVertex(
  uint id [[vertex_id]],
  const device OverlayVertex *vertices [[buffer(0)]]) {
  OverlayVertexOut out;
  out.position = float4(vertices[id].position, 0.0, 1.0);
  out.color = vertices[id].color;
  return out;
}

fragment float4 overlayFragment(OverlayVertexOut in [[stage_in]]) {
  return in.color;
}
