# Compatibility And Known Limitations

## Deployment

- Docker Compose is the primary owner-install path.
- Direct Mix setup is supported for development and contribution.
- HueWorks is intended only for a trusted local network and has no browser authentication.
- The application listens over HTTP. A private reverse proxy may provide browser-facing HTTPS when `PHX_HOST`, `PHX_SCHEME`, and `PHX_URL_PORT` describe that canonical URL.
- User-initiated ZIP/postal-code lookup sends only the country and postal code to `api.zippopotam.us`; manual coordinates and browser geolocation remain available alternatives.

## Bridges

- HueWorks currently supports multiple Hue bridges, but only one enabled Caseta, Home Assistant, and Zigbee2MQTT bridge of each type.

### Philips Hue

- Local mDNS and the bounded official Hue discovery service are supported.
- Link-button pairing and API-key creation happen inside HueWorks.
- The current integration uses the Hue v1 HTTP API for import and control.

### Lutron Caseta

- Import, control, Pico discovery, Pico binding, and LEAP event updates are supported for bridges with valid LEAP certificates.
- Commands reuse a dedicated LEAP connection separate from the Pico and zone event stream. HueWorks allows one outstanding command per bridge and defaults to 125 ms between starts (8 per second). This is a pacing choice, not a published Lutron limit. Override the Caseta rate with the `:caseta` entry in `:bridge_command_rates`.
- Successful control traces include `connection_ms` (zero when the socket was already warm) and `request_ms` (send through acknowledgement). Neither measures when a bulb finishes fading.
- HueWorks retries temporary failures, including timeouts and throttling. A rejected command (for example, an unsupported fade) is logged without retrying or substituting a different command.
- Connection validation performs a read-only LEAP request.
- HueWorks sends explicit on, off, and brightness fades to recognized LEAP dimmers. After brightness scaling, positive durations round to the nearest whole second with a one-second minimum. Half seconds round up. Zero or unset durations use the device's default fade. Physical fade behavior still needs validation on hardware. [LEAP duration format](https://github.com/gurumitts/pylutron-caseta/blob/v0.30.1/src/pylutron_caseta/smartbridge.py#L1440-L1447)
- Guided certificate acquisition is not yet implemented; certificate upload remains a pre-release setup limitation.
- Fan speed controllers and window coverings (shades, blinds, drapes) are not imported; the import review lists them under "Not imported".

### Home Assistant Import

- Official local mDNS instance discovery is supported.
- Browser authorization stores refreshable credentials and is the normal setup path. A manually supplied long-lived access token remains a non-refreshable fallback.
- Import supports light entities, supported groups, areas, ZHA group metadata, and external scene mapping.
- Light entities disabled in Home Assistant are not imported; the import review lists them under "Not imported".
- Light entities with no unique ID in Home Assistant (for example a YAML-configured light without `unique_id`) are not imported, because nothing would recognize them again after a rename; the import review lists them under "Not imported". Add a `unique_id` to the entity's YAML to import it.
- Import native Hue, Caseta, and Zigbee2MQTT bridges before Home Assistant. Reverse ordering can leave visible wrapper/native twins that require later cleanup.

### Zigbee2MQTT

- Plain MQTT on TCP is supported, with optional username/password and custom base topic.
- Setup validates retained `bridge/devices` and `bridge/groups` JSON before saving.
- MQTT-over-TLS is not currently supported.
- Multi-channel devices (multi-gang dimmers, multi-channel LED controllers) are not imported; the import review lists them under "Not imported". Importing each channel as its own light is not yet supported.
- Broker discovery is not guaranteed; manual broker configuration remains authoritative.

### Extended-Warm Profiles

- Home Assistant and Zigbee2MQTT lights and groups with color and temperature support can use extended-warm profiles to simulate whites below their native range with color. Native Hue lights cannot yet.
- The starting parameters preserve the warm curve to within one rounding step (0.000001 in xy). Actual color matching still needs visual confirmation on the fixture. See [Extended-Warm Profiles](extended-warm-profiles.md).

## Integrations

### Home Assistant MQTT Export

- Scene controls, per-Area scene selectors, a shared Meta Scene selector, opt-in lights/groups, and writable Presence Inputs are supported.
- Global sunrise and sunset bounds are editable through MQTT text entities. An unset bound is an empty text state; see [Circadian Timing And Global Bounds](circadian-timing.md).
- MQTT settings describe export from HueWorks to Home Assistant; they are separate from importing Home Assistant as a bridge.

### HomeKit

- On/off behavior is the stable capability.
- Brightness, color, and color temperature are available for entities that support them. Writes are answered immediately and applied off the HomeKit request path. Brightness has been used against Apple Home on hardware; color, temperature, and identity survival across topology changes have not yet been verified there, so treat those as beta.
- Brightness, color, and temperature writes are refused for a light the HueWorks scene active in its area covers; the scene owns those attributes. A brightness write that would switch such a light off (0) or on (to a light that is off) is a power request and is accepted; the scene sets the level. A light the active scene does not cover (one that joined the area after the scene was last saved) takes the written values as if no scene were active.
- Color temperature is published over 2000 K to 7142 K and clamped to each entity's calibrated range when applied.
- Color and temperature should not be treated as release-quality behavior.
- Docker requires the HomeKit host-network overlay for reliable mDNS advertisement on Linux.

### AI API And MCP

- The API is opt-in and intended for local diagnostics and explicit normal control actions.
- It is not a remote-access security boundary and must not be exposed publicly.
