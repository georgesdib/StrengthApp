# StrengthIntents

StrengthIntents provides the read-only and write App Intents exposed to Siri and
Shortcuts. Intent entities use server-backed facts and registered providers
instead of duplicating training policy in Swift.

## Entities

``ExerciseEntity`` represents an exercise in the server-backed library. The
entity carries only the exercise identifier and display name needed for intent
parameters.

## Intent providers

``IntentDataProviding`` is the boundary between intents and the live iPhone or
watch application state. ``IntentServices`` owns provider registration and lookup.

## Digests

Digest types are presentation-safe, server-grounded summaries for read-only
intent responses. They must not synthesize prescriptions or apply progression
rules.

## Topics

- ``ExerciseEntity``
- ``ExerciseEntityQuery``
- ``IntentDataProviding``
- ``IntentServices``
- ``ReadOnlyIntentQuery``
