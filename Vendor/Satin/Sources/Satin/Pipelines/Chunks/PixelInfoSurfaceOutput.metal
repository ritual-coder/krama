// Populates 'surface' (SurfaceOutput) from 'pixel' (PixelInfo) after pbrInit has run.
// Albedo is the gamma-corrected base color before lighting accumulation, which is correct
// for SSGI and other effects that need the pre-lit surface color.
surface.albedo    = half3(clamp(pixel.material.baseColor, float3(0.0f), float3(65000.0f)));
surface.alpha     = half(pixel.material.alpha);
surface.normal    = half3(pixel.normal);
surface.roughness = half(pixel.material.roughness);
surface.metalness = half(pixel.material.metallic);
surface.ao        = half(pixel.material.occlusion);
surface.emissive  = half3(clamp(pixel.material.emissiveColor, float3(0.0f), float3(65000.0f)));
