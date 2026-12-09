/// Support/donation abstraction, per distribution channel (§7 of the
/// architecture plan).
///
/// Founding commitment: **every OpenTrail feature is free forever**. Support
/// is either (a) a purely *cosmetic* supporter purchase on the App Store /
/// Google Play — explicitly compliant with store rules and clearly labeled —
/// or (b) a zero-fee direct donation link on F-Droid / direct-APK / GitHub
/// channels, where 100% of the donation reaches the developer.
///
/// The app binary is identical across channels; only the provider differs.
library;

/// A labeled external donation destination.
class DonationLink {
  const DonationLink(this.label, this.url);

  final String label;
  final String url;
}

/// How this build accepts support.
abstract interface class SupportProvider {
  /// Distribution channel identifier (e.g. `store-iap`, `external`).
  String get channelName;

  /// Whether this channel can offer the cosmetic supporter IAP
  /// (custom app icons, compass styles, supporter badge). All features
  /// remain free regardless.
  bool get cosmeticIapAvailable;

  /// Zero-fee direct donation links (empty on store channels, where IAP is
  /// the only store-compliant mechanism).
  List<DonationLink> donationLinks();
}

/// App Store / Google Play build: cosmetic Supporter IAP only.
///
/// The purchase screen must carry the explicit note that all OpenTrail
/// features are free forever and the purchase is purely cosmetic support.
class StoreIapSupportProvider implements SupportProvider {
  @override
  String get channelName => 'store-iap';

  @override
  bool get cosmeticIapAvailable => true;

  @override
  List<DonationLink> donationLinks() => const [];
}

/// F-Droid / direct-APK / GitHub / web build: direct zero-fee donations.
class ExternalDonationSupportProvider implements SupportProvider {
  const ExternalDonationSupportProvider();

  @override
  String get channelName => 'external';

  @override
  bool get cosmeticIapAvailable => false;

  @override
  List<DonationLink> donationLinks() => const [
        DonationLink(
          'Buy Me a Coffee',
          'https://buymeacoffee.com/opentrail',
        ),
        DonationLink(
          'GitHub Sponsors',
          'https://github.com/sponsors/parkertheplank',
        ),
        DonationLink(
          'Liberapay',
          'https://liberapay.com/opentrail',
        ),
      ];
}

/// Selects the provider for the current build flavor.
SupportProvider supportProviderForBuildFlavor({required bool fromStore}) {
  return fromStore
      ? StoreIapSupportProvider()
      : const ExternalDonationSupportProvider();
}
