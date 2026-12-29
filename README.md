# OuraApp

An iPhone app that reads an Oura ring over Bluetooth, shows what it measured and adds it to
Apple Health. It needs no Oura account and sends your health data nowhere.

It is built on [open_oura](https://github.com/Akerbalnerd/open_oura), the open-source
implementation of the ring's protocol. It is not made or endorsed by Oura, and it is not a medical
device.

**Status:** tested against a simulated ring only. It has not been used with a real ring or real
Frame glasses yet.

## What it does

- Pairs with a factory-reset ring, or uses the key of a ring that is already paired.
- Downloads the ring's history, in the app and in the background when iOS allows it.
- Shows sleep stages, resting heart rate, HRV, breathing, blood oxygen, skin temperature, heart
  rate and active energy, with trends.
- Shows a live heart rate.
- Switches the ring's automatic measurements on and off.
- **Experiments:** log your evenings and compare the nights that follow.
- **Breathing:** slow breathing with your live heart rate.
- **Smart alarm** (iOS 26 and later): rings earlier when you stir. Keep a normal alarm as a backup.
- **Gestures:** double tap, triple tap or shake the ring. The thresholds are guesses until someone
  tunes them with a real ring.
- **Automations:** a notification when a night meets your rule. On iOS 27 it can start a Shortcut.

### On Brilliant Labs Frame glasses

- **Teleprompter:** your script page by page, turned by the ring, a tap on the glasses or a timer.
- **Directions:** the next turn on a walking or cycling route (cycling from iOS 26 on). Routes come
  from Apple Maps, so Apple receives your position and destination.

Frame pairs with one phone at a time. While this app is connected, it interrupts the program that
runs on the glasses, and starts it again when you disconnect. Nothing is stored on them.

### What goes into Apple Health

| Apple Health | From the ring |
| --- | --- |
| Heart rate | Median of each minute's beats |
| Resting heart rate | Lowest half-hour average of the night |
| HRV (SDNN) | Calculated from the overnight beats, per five minutes |
| HRV (RMSSD), iOS 27 and later | The ring's own value, per five minutes |
| Sleep | Time in bed from the ring, stages from open_oura's sleep classifier |
| Respiratory rate | Median per five minutes of sleep |
| Blood oxygen | The ring's percentage, or converted from its optical ratio (Ring 4 and 5) |
| Active energy | The ring's activity level, with your resting metabolism |

Skin temperature stays in the app, because Apple Health has no matching type that other apps may
write. Steps are missing: the ring sends movement features, and turning them into steps takes a
model that belongs to Oura.

## Pairing takes the ring away from the Oura app

A ring accepts one key at a time. To use this app you factory-reset the ring, which erases what is
still on it and disconnects it from the Oura app. Sync with the Oura app first. To go back,
factory-reset it again and set it up in the Oura app.

Copy the key from **Ring › Ring key** and keep it safe. Without it, a new phone can only use the
ring after another reset.

## Build it

You need a Mac with Xcode 26 or later (as new as your iPhone's iOS, so Xcode 27.3 for iOS 27.3), [Rust](https://rustup.rs) and
[XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
scripts/build-core.sh       # Rust core; again after every change in core/
cd ios && xcodegen          # creates OuraApp.xcodeproj; again after adding files
open OuraApp.xcodeproj
```

In Xcode, choose your team under **Signing & Capabilities**, change the bundle identifier to one of
your own, connect your iPhone and press Run.

To look around without a ring, choose **sample data** on the first screen. It works in the
simulator too. On an iPhone, real Frame glasses work with sample data as well: tap them, or use the
buttons on the iPhone.

## How it is put together

- `core/` is Rust. It uses the open_oura crates for the protocol, storage and sleep analysis, and
  turns the ring's events into health data. `frame.rs` lays out what the glasses show, `route.rs`
  follows a route. `sim.rs` is a simulated ring for tests and sample data.
- `ios/` is Swift. It does the Bluetooth connection, Apple Health and the screens.

The raw events are kept in an open_oura database, so better decoders can be applied to old data.
Everything shown is derived from it.

`cargo test` in `core/` runs without a Mac. CI also runs the app in a simulator and keeps
screenshots of every screen.
