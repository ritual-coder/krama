#if defined(USE_IBL)
#if defined(HAS_REFRACTION_MAP)
pbrIndirectLighting(irradianceMap, reflectionMap, brdfMap, refractionMap, pixel);
#else
pbrIndirectLighting(irradianceMap, reflectionMap, brdfMap, pixel);
#endif
#elif defined(HAS_REFRACTION_MAP) && defined(HAS_TRANSMISSION)
pbrScreenSpaceTransmission(refractionMap, pixel);
#endif
