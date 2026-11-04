# FlagFix pour Swift

Client des **feature flags** et de l’**analytics** FlagFix pour iOS, macOS, tvOS et watchOS. Swift 5.9+. iOS 13, macOS 10.15, tvOS 13, watchOS 6.

Le produit Swift Package Manager s’appelle `FlagFix`. `URLSession` est appelé de façon bloquante : `start`, `refreshFlags`, `identify` et `flush` ne doivent pas tourner sur le thread principal.

Pour une application iOS, préférer [sdk-ios-flagfix](https://github.com/pmfix-ai/sdk-ios-flagfix). Il pose la file sur disque, observe le réseau et flush au passage en arrière-plan.

## Installer

Dans Xcode : File → Add Package Dependencies →

```
https://github.com/pmfix-ai/sdk-swift-flagfix.git
```

Ou dans `Package.swift` :

```swift
.package(url: "https://github.com/pmfix-ai/sdk-swift-flagfix.git", branch: "main")
```

Produit à lier : `FlagFix`.

```bash
swift test
```

## Choisir la clé

| Fabrique | Clé | Évaluation |
| --- | --- | --- |
| `FlagFixClient.forServer(serverKey:apiHost:)` | server | `POST /api/v1/runtime/evaluate-all` |
| `FlagFixClient.forClient(clientKey:apiHost:)` | client | `POST /api/v1/runtime/evaluate-public` |

En-tête : `X-FlagFix-Sdk-Key`. `apiHost` et la clé sont obligatoires. Le port `18080` envoie l’ingest vers `18081`. `ingestHost` force l’hôte.

Sur un appareil, utiliser une clé **client**.

## Démarrage

```swift
let client = FlagFixClient.forClient(
    clientKey: "ff_development_client-sdk.xxxx",
    apiHost: "https://api.flagfix.io"
)
try client.start()
try client.identify("user_123", traits: ["plan": "pro"])
if client.hasFeature("new_checkout") {
    client.track("checkout_started", properties: ["productId": "p1"])
}
let view = try client.getExperimentFlag("checkout_color", fallback: "green", hasFallback: true)
_ = try client.flush()
_ = client.shutdown()
```

`start()` charge les flags. Une erreur réseau est mémorisée dans `diagnostics().lastError` et les flags par défaut restent utilisés quand l’appel ne jette pas une erreur de transport au moment du `try`.

Il n’y a pas de timer. Appeler `flush()` soi-même, ou laisser le plugin iOS le faire.

## Constructeur complet

```swift
let client = FlagFixClient(
    sdkKey: clientKey,
    apiHost: "https://api.flagfix.io",
    mode: "client",
    ingestHost: nil,
    maxEvents: 20,
    defaultFlags: ["beta_banner": false],
    transport: nil,
    storage: FlagFixFileStorage(directory: directory),
    connectivity: FlagFixManualConnectivity(online: true)
)
```

## Flags

L’évaluation est faite par la gateway.

- `hasFeature(_:fallback:)` lit `enabled`.
- `getValue(_:fallback:hasFallback:)`. Valeur absente sur un flag présent : `enabled`.
- `getFlag(_:)` retourne la fiche ou `nil`.
- `refreshFlags()` envoie `If-None-Match`. Un `304` garde le snapshot.
- `defaultFlags` comble les clés absentes.

`hasFeature` et `getValue` n’envoient pas d’exposition.

`identify`, `bindUser` et `reset` oublient l’ETag, reviennent aux défauts et ignorent une évaluation encore en vol. `setTraits` ne vide pas la déduplication d’exposition.

## Expériences

`getExperimentFlag` envoie `$exposure` seulement si `experiment.inExperiment` et `experiment.id` sont présents. Sinon `NOT_IN_EXPERIMENT`.

`trackExperimentExposure` a la même condition. `trackExposure` expose un flag sans exiger une expérience.

Déduplication jusqu’au prochain `identify`, `bindUser` ou `reset`. Clé `{sujet}:exp:{experimentId}` ou `{identité}:{flagKey}`. Propriétés : `featureKey`, `variant`, `configurationVersion`, `experimentId`, `subjectType` (défaut `USER`), `subjectKey`.

## Analytics

- `track(_:properties:)`
- `identify(_:traits:)` envoie `$identify`, ou `IDENTIFY_UNCHANGED`
- `bindUser` pose l’identité sans événement
- `setTraits` met à jour le contexte d’évaluation
- `reset` crée un nouvel `$device:{uuid}`

Ciblage : `userId` s’il existe, sinon `anonymousId`.

## File, disque et connexion

Lot de 20, 256 KiB, plafond 1000 (`QUEUE_FULL`).

| Situation | Effet |
| --- | --- |
| 202 ou 2xx | retire acceptés, doublons et rejets non rejouables |
| 401 ou 403 | suspend jusqu’à `resume()` |
| 5xx ou erreur réseau | remet le lot en file |
| hors ligne | `flush` ne contacte pas l’ingest |
| `track` avant `start` | `NOT_STARTED` |
| nom vide | `INVALID_EVENT` |
| après `shutdown` | `SHUTTING_DOWN` |

`FlagFixMemoryStorage` (défaut) vit avec le processus. `FlagFixFileStorage` écrit `flagfix-session.json` (identité + file) et le relit au `start`.

`FlagFixAlwaysOnline` (défaut) envoie toujours. `FlagFixManualConnectivity` et `setOnline(false)` bloquent l’envoi. `setOnline(true)` relance `flush`.

`diagnostics()` : file, compteurs, `exportSuspended`, `lastError`, version de configuration.

## Transport

`FlagFixTransport.exchange(method:url:headers:body:)` retourne `FlagFixHTTPResult`. Le défaut est `URLSession`, en synchrone.

## Ce que cette version ne fait pas

Pas de timer, pas de SSE, pas de cache disque des flags. Le fichier ne contient que l’identité et la file d’analytics. Le plugin iOS ajoute le réseau système et le cycle de vie de l’application.
