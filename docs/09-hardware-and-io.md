# 09 — Hardware, Audio & Network I/O

Krama is built to sit at the center of your physical and software studio — sharing zero-copy GPU textures with other apps and exchanging real-time signals with synthesizers, lighting desks, microcontrollers, and IoT sensors.

---

## 1. Syphon & NDI (Zero-Copy Video Sharing)

### Syphon (Local macOS GPU Frame Sharing)
Share textures between Krama, TouchDesigner, Resolume, MadMapper, VDMX, Processing, or Blender with zero CPU readback:

```bash
# List all active Syphon servers on your Mac
krm syphon list

# Pull a Syphon server into Krama
krm syphon in "Arena - Composition"

# Publish any Krama pane out over Syphon
krm syphon out stage_mix "Krama Main"
# Or toggle publish directly on a node in the Inspector
```

### NDI (Network Video Over LAN)
Receive or transmit low-latency video streams over Ethernet/Wi-Fi (configure NDI runtime path in **Settings → Connections** if installed in a custom path):

```bash
krm ndi status
krm ndi list
krm ndi in "STUDIO-CAM (NDI)"
krm ndi out stage_mix "Krama-Stage1"
```

---

## 2. Audio Reactivity & Pure Data (`.pd`)

### Audio Input & FFT Bands
```bash
# Open an audio file or live microphone/interface input
krm node add audio mic1
krm node add audio-bands fft1
krm connect mic1 fft1

# Patch bass, mid, high, rms, or onset energy to any parameter
krm patch 'audio.bass -> plasma.glsl.scale' --range 4 16
krm patch 'audio.onset -> rings.metal.ring_count' --range 10 45
```

### Pure Data (`.pd`) Patches
Drop any `.pd` audio/control patch into Krama (or open via `krm preview synth.pd`) to run generative DSP right alongside your GPU graph.

---

## 3. MIDI, Gamepad & OSC / OSCQuery

### CoreMIDI & Gamepad
- Connect any USB/Bluetooth MIDI controller or Xbox/PlayStation/Switch gamepad — Krama detects devices automatically in **Settings → Connections**.
- Bind any knob, fader, button, or joystick in one click with **Learn**:
  ```bash
  # Move any MIDI knob, OSC slider, or gamepad axis right after running:
  krm learn plasma.glsl.scale

  # Inspect connected gamepads
  krm gamepad list
  ```
- Send MIDI out from the Patchbay with a `midi-out` node (`krm node add midi-out synth_out`).

### OSC & OSCQuery
Krama exposes its entire live graph over **OSC** and **OSCQuery** (for auto-discovery by TouchDesigner, Chataigne, VDMX, or mobile OSC apps):

```bash
# Inspect Krama's OSCQuery server and browse external OSCQuery trees
krm oscquery status
krm oscquery start
krm oscquery tree

# Browse and connect to an external OSCQuery host
krm oscquery browse http://127.0.0.1:9001
krm oscquery connect http://127.0.0.1:9001

# Send outgoing OSC from the Patchbay
krm node add osc-out light_osc
```

---

## 4. DMX / Art-Net (Stage Lighting)

Drive real DMX512 lighting fixtures and LED strips over Art-Net directly from Krama's signals, audio reactivity, or sampled video colors:

```bash
krm node add dmx stage_lights
krm connect lfo1 stage_lights

# Inspect exact 0–255 DMX byte values live with MonitorNode!
krm monitor stage_lights
```

---

## 5. MQTT & USB Serial / Arduino Firmata

Bring physical sensors, ESP32/Arduino boards, and smart-space telemetry straight onto Krama's Parameter Bus:

### MQTT
```bash
krm mqtt connect mqtt://127.0.0.1:1883
krm mqtt subscribe "studio/sensors/#"
krm mqtt values

# Bind incoming /mqtt/<topic> values to any visual parameter
krm patch '/mqtt/studio/sensors/temp -> plasma.glsl.scale' --range 2 14
```

### USB Serial & Arduino Firmata
```bash
# Discover connected USB serial devices
krm serial ports

# Connect to a serial stream or Firmata board
krm serial connect /dev/cu.usbmodem1101 115200
krm serial values

# Bind /serial/<port>/<ch> to a parameter
krm patch '/serial/usbmodem1101/0 -> ripple.fs.strength' --range 0 0.04
```

---

## 6. Config-Driven Creative App Bridges

Krama includes built-in bidirectional bridge presets (control + texture routing) for **TouchDesigner, Blender, Rhino, Godot, Unreal Engine, Unity, and Figma**, plus an **OpenAPI schema compiler** that turns any local REST API into live `krm` commands:

```bash
# List available creative app bridge presets
krm bridge presets

# Activate a bridge (e.g. TouchDesigner or Blender)
krm bridge connect touchdesigner
krm bridge list

# Compile a local OpenAPI spec into live krm commands
krm bridge openapi http://127.0.0.1:8080/openapi.json
```

---

Previous: [← 08 — Local AI, Vision & Agents](08-local-ai-and-agents.md) · Next: [**10 — CLI & Configuration Reference →**](10-cli-and-config-reference.md)
