#include "../TextureTransform.metal"
#include "Lighting.metal"
#include "Material.metal"
#include "PixelInfo.metal"

#if defined(IRRADIANCE_MAP) && defined(REFLECTION_MAP) && defined(BRDF_MAP)
#define USE_IBL true
#endif

#include "PbrUtilities.metal"
#include "PbrEvaluate.metal"

#include "PbrInit.metal"
#include "PbrDirectLighting.metal"
#if defined(USE_IBL) || (defined(HAS_REFRACTION_MAP) && defined(HAS_TRANSMISSION))
#include "PbrImageBasedLighting.metal"
#endif

#include "PbrTonemap.metal"
