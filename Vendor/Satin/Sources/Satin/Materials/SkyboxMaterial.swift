//
//  SkyboxMaterial.swift
//  Satin
//
//  Created by Reza Ali on 4/19/20.
//

import Metal
import simd

open class SkyboxMaterial: BasicTextureMaterial {
    override public var texture: MTLTexture? {
        willSet {
            if let newTexture = newValue, newTexture.textureType != .typeCube {
                fatalError("SkyboxMaterial expects a Cube Texture")
            }
        }
    }

    public var texcoordTransform: simd_float4x4 {
        get {
            textureTransform
        }
        set {
            textureTransform = newValue
        }
    }

    public var environmentIntensity: Float {
        get {
            get("Environment Intensity", as: FloatParameter.self)!.value
        }
        set {
            set("Environment Intensity", newValue)
        }
    }

    public var blur: Float {
        get {
            get("Blur", as: FloatParameter.self)!.value
        }
        set {
            set("Blur", newValue)
        }
    }

    public var tonemapping: Tonemapping = .aces {
        didSet {
            if oldValue != tonemapping, let shader = shader as? SkyboxShader {
                shader.tonemapping = tonemapping
            }
        }
    }

    public var gammaCorrection: Float {
        get {
            get("Gamma Correction", as: FloatParameter.self)!.value
        }
        set {
            set("Gamma Correction", newValue)
        }
    }

    public var exposure: Float {
        get {
            get("Exposure", as: FloatParameter.self)?.value ?? 1.0
        }
        set {
            set("Exposure", newValue)
        }
    }

    public var proceduralSky: Bool = false {
        didSet {
            if oldValue != proceduralSky, let shader = shader as? SkyboxShader {
                shader.proceduralSky = proceduralSky
            }
        }
    }

    public var skyHorizonColor: simd_float4 {
        get { get("Sky Horizon Color", as: Float4Parameter.self)?.value ?? simd_float4(0.6, 0.45, 0.35, 1) }
        set { set("Sky Horizon Color", newValue) }
    }

    public var skyZenithColor: simd_float4 {
        get { get("Sky Zenith Color", as: Float4Parameter.self)?.value ?? simd_float4(0.05, 0.12, 0.28, 1) }
        set { set("Sky Zenith Color", newValue) }
    }

    public var sunColor: simd_float4 {
        get { get("Sun Color", as: Float4Parameter.self)?.value ?? simd_float4(1.0, 0.85, 0.65, 1) }
        set { set("Sun Color", newValue) }
    }

    public var sunParams: simd_float4 {
        get { get("Sun Params", as: Float4Parameter.self)?.value ?? simd_float4(0.4, 0.3, 0.85, 1.2) }
        set { set("Sun Params", newValue) }
    }

    public init(context: Context, tonemapping: Tonemapping = .aces, gammaCorrection: Float = 1.0) {
        super.init(context: context)
        blending = .disabled
        depthWriteEnabled = false
        initalizeParameters(tonemapping: tonemapping, gammaCorrection: gammaCorrection)
    }

    public init(context: Context, texture: MTLTexture, sampler: MTLSamplerState? = nil, tonemapping: Tonemapping = .aces, gammaCorrection: Float = 1.0) {
        super.init(context: context)
        if texture.textureType != .typeCube {
            fatalError("SkyboxMaterial expects a Cube texture")
        }
        self.texture = texture
        if let sampler { self.sampler = sampler }
        blending = .disabled
        depthWriteEnabled = false
        initalizeParameters(tonemapping: tonemapping, gammaCorrection: gammaCorrection)
    }

    private func initalizeParameters(
        tonemapping: Tonemapping = .aces,
        gammaCorrection: Float = 1.0,
        environmentIntensity: Float = 1.0,
        blur: Float = 0.0,
        texcoordTransform: simd_float4x4 = matrix_identity_float4x4
    ) {
        self.tonemapping = tonemapping
        self.gammaCorrection = gammaCorrection
        self.exposure = 1.0
        self.environmentIntensity = environmentIntensity
        textureTransform = texcoordTransform
    }

    public required init(context: Context) {
        super.init(context: context)
        blending = .disabled
        depthWriteEnabled = false
        initalizeParameters()
    }

    public required init(from decoder: Decoder) throws {
        try super.init(from: decoder)
        blending = .disabled
        depthWriteEnabled = false
    }

    override public init(context: Context, texture: MTLTexture?, sampler: MTLSamplerState? = nil, flipped: Bool = false) {
        super.init(context: context)
        if let texture = texture, texture.textureType != .typeCube {
            fatalError("SkyboxMaterial expects a Cube texture")
        }
        self.texture = texture
        if let sampler { self.sampler = sampler }
        blending = .disabled
        depthWriteEnabled = false
        initalizeParameters()
    }

    override public func setupShaderRenderingConfiguration(_ shader: Shader) {
        super.setupShaderRenderingConfiguration(shader)
        guard let skyboxShader = shader as? SkyboxShader else { return }
        skyboxShader.tonemapping = tonemapping
        skyboxShader.proceduralSky = proceduralSky
    }

    override open func createShader() -> Shader {
        return SkyboxShader(context: context, label: label, pipelineURL: getPipelinesMaterialsURL(label)!.appendingPathComponent("Shaders.metal"))
    }
}
