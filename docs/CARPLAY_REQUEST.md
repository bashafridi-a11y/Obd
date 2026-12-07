# CarPlay entitlement request

Submit at developer.apple.com/contact/carplay. Fill in the bracketed items.

**App name:** OBD Diagnostics

**Bundle ID:** com.bashafridi.obd.app

**Team ID:** [your Team ID]

**CarPlay app category:** Driving Task

## Short description

A vehicle diagnostics app that connects to a standard OBD-II adapter (Bluetooth LE or Wi-Fi) and
shows live engine data and diagnostic trouble codes. On CarPlay it gives the driver a glanceable
read-out of key engine values and warns them when a value goes out of range, such as engine
overheating or low battery voltage.

## Full description of the CarPlay experience

The iPhone app reads data from the vehicle's on-board diagnostics port through a standard ELM327 or
STN adapter, using SAE J1979 OBD-II and the manufacturer diagnostic protocols set up in the app. It
supports petrol, diesel and electric vehicles.

The CarPlay interface is a simple read-only tab bar with two tabs:

1. **Live:** a CPInformationTemplate listing up to eight values the driver chose on the phone, such
   as engine speed, coolant temperature, boost pressure, battery voltage, fuel economy or EV state of
   charge, plus connection status. Values update about once a second. There is one button to connect
   or disconnect the adapter.
2. **Codes:** a CPListTemplate with one action, "Read trouble codes". It lists any stored and pending
   fault codes with a short plain-language description.

When a monitored value crosses a warning threshold (for example coolant above 105 °C), the app shows
a CPAlertTemplate with a single OK button. Each value can raise at most one alert per minute.

All set-up and every action that could affect the vehicle stay on the iPhone and are never available
in CarPlay. That includes choosing gauges, entering settings, clearing fault codes, the raw command
terminal and the bus monitor.

## Why this is a driving task

The app gives the driver information about the vehicle's condition while driving: engine
temperature, charging-system voltage, turbo boost, fuel consumption and active fault codes. An early
warning such as engine overheating or a failing alternator lets the driver stop safely before the
vehicle breaks down. This is information about the vehicle being driven, presented in the same
glanceable way as instrument-cluster warnings.

## Templates used

CPTabBarTemplate, CPInformationTemplate, CPListTemplate and CPAlertTemplate. No custom drawing,
maps, video, text entry or keyboard.

## Driver distraction and safety

- CarPlay shows short labelled values only, with no charts or fast-moving graphics. The values
  refresh at most once a second.
- The driver chooses which values appear while parked, on the iPhone.
- The car screen never asks for input beyond a single tap, and no list goes deeper than one level.
- Alerts are rate-limited and dismissed with a single tap.
- Nothing on CarPlay can send commands that change the vehicle's state. Clearing codes and raw
  commands are available only on the iPhone.
- The app works without an internet connection and collects no personal data.

## Availability

Planned for TestFlight first, then the App Store. [Worldwide / list countries]

## Contact

[Your name, email]
