# Grafana Faro Flutter SDK

<img src="./doc/assets/faro_logo.png" alt="Grafana Faro logo" width="500" />

[![Flutter checks](https://github.com/grafana/faro-flutter-sdk/actions/workflows/flutter_checks.yml/badge.svg)](https://github.com/grafana/faro-flutter-sdk/actions/workflows/flutter_checks.yml)
![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)
[![pub package](https://img.shields.io/pub/v/faro.svg)](https://pub.dev/packages/faro)
![iOS](https://img.shields.io/badge/iOS-supported-brightgreen?logo=apple&logoColor=white)
![Android](https://img.shields.io/badge/Android-supported-brightgreen?logo=android&logoColor=white)
![Web](https://img.shields.io/badge/Web-beta%20(community)-yellow?logo=googlechrome&logoColor=white)

The Grafana Faro Flutter SDK enables real user monitoring (RUM) for mobile applications by instrumenting Flutter apps to collect telemetry.

> **Note:** [Grafana Frontend Observability](https://grafana.com/products/cloud/frontend-observability-for-real-user-monitoring/) is built for web applications — there is currently no official mobile observability product from Grafana.
>
> This SDK enables mobile telemetry collection using the Faro protocol. It can work well for many use cases, but please be aware that it is not yet backed by a dedicated mobile product experience in Grafana Cloud.
>
> **What you can expect:**
>
> - Session tracking and error monitoring work similarly to web applications
> - All telemetry data is stored in Loki/Tempo, allowing you to create custom dashboards and run queries in Grafana
> - Data can be forwarded to [Grafana Alloy](https://grafana.com/docs/alloy/latest/) (with faro receiver enabled) and routed to any observability backend of your choice

## Features

The Faro Flutter SDK provides real user monitoring capabilities including:

- **Device Information**: OS, version, Flutter version
- **Device and Network State**: Battery, thermal and network state on every signal. Each group can be turned off with `FaroConfig.dynamicDeviceState`
- **Application Information**: App name, version, environment
- **Session Information**: Session tracking and events
- **Performance Monitoring**:
  - App CPU and memory while the app is visible
  - Cold/warm start metrics
  - ANR (Application Not Responding) detection
- **Error Tracking**: Automatic capture of Flutter errors and exceptions
- **User Interaction**: Track user events, interactions, navigation patterns, and complete user flows through your application
- **User Actions**: Group related telemetry under a single action context to track end-to-end user interactions
- **HTTP Network Monitoring**: Request/response details and timing
- **Asset Loading**: Track asset loading performance
- **Offline Support**: Opt-in persistent delivery with bounded storage and
  automatic retries, through `FaroConfig.offlineStorage`
- **Web (beta, community-supported)**: Core telemetry in Flutter web builds. See the [web docs](./doc/web.md) for what is and is not supported

See [SDK Reference](./doc/Reference.md) for complete documentation.

## Getting Started

### Installation

Add the following dependencies to your `pubspec.yaml`:

```yaml
dependencies:
  faro: ^<latest_version>
```

### Initialize Faro

Add the following snippet to initialize Faro Monitoring with the default configurations:

```dart
HttpOverrides.global = FaroHttpOverrides(HttpOverrides.current); // enable HTTP tracking

Faro().runApp(
  optionsConfiguration: FaroConfig(
      appName: "<App_Name>",
      appVersion: "1.0.0",
      appEnv: "Production",
      apiKey: "<API_KEY>",
      collectorUrl: "faro receiver endpoint",
      collectorHeaders: {
        ... // custom headers to be sent with each request to the collector url
      }
      // ... other configurations
  ),
  appRunner: () => runApp(
    FaroAssetTracking(
      child: FaroUserInteractionWidget(child: MyApp())
    )
  ),
);
```

## Documentation

- [SDK Reference](./doc/Reference.md) — Getting started, features, configuration, and API usage

## Releases

Faro releases follow the [Semantic Versioning](https://semver.org/) naming scheme: `MAJOR.MINOR.PATCH`.

- `MAJOR`: Major releases include large new features which will significantly change how Faro operates and possible backwards-compatibility breaking changes.
- `MINOR`: These releases include new features which generally do not break backwards-compatibility.
- `PATCH`: Patch releases include bug and security fixes which do not break backwards-compatibility.

## Contributing

Contributions to the Faro Flutter SDK are welcome! Please see our [Contributing Guidelines](CONTRIBUTING.md) for detailed information on how to get started, submit issues, and contribute code.

For questions about the project or need help getting started, feel free to open an issue or ask in [#mobile-o11y](https://grafana.slack.com/archives/C0C9WH7JRPB) on the Grafana Community Slack.

## Support

- Documentation: [SDK Reference](./doc/Reference.md)
- GitHub Issues: [Report bugs or request features](https://github.com/grafana/faro-flutter-sdk/issues)
- Grafana Community Slack: [#mobile-o11y](https://grafana.slack.com/archives/C0C9WH7JRPB) - questions and feedback on Grafana mobile observability

## License

Grafana Faro Flutter SDK is distributed under the terms of the [Apache License 2.0](LICENSE).
