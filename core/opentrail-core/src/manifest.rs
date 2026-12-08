//! Signed pack manifests (§4.2 of the architecture plan).
//!
//! Regional data packs (`.pmtiles` vector/terrain/imagery, `.otg` trail
//! graphs, `.sqlite` catalogs) are distributed from static mirrors. Their
//! integrity is guaranteed by a `manifest.json` signed with **Ed25519**,
//! containing per-file SHA-256 checksums and the mirror URL list.
//!
//! The signed payload is the canonical JSON serialization of
//! [`PackManifest`] (serde's field-order-stable struct serialization), so
//! [`sign_manifest`] and [`verify_manifest`] agree byte-for-byte on what was
//! signed regardless of map key ordering in a re-serialized file.

use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use thiserror::Error;

/// Current manifest format version.
pub const MANIFEST_FORMAT_VERSION: u32 = 1;

/// One data pack file in a manifest.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PackEntry {
    /// Stable pack identifier (e.g. `dc-base`).
    pub id: String,
    /// Region identifier the pack belongs to (e.g. `us-district-of-columbia`).
    pub region: String,
    /// Pack kind (e.g. `pmtiles`, `otg`, `sqlite`).
    pub kind: String,
    /// File name within the pack directory.
    pub filename: String,
    pub size_bytes: u64,
    /// SHA-256 of the file contents, lowercase hex.
    pub sha256: String,
    /// RFC 3339 build timestamp of the underlying data.
    pub built_at: String,
    /// Mirror base URLs that serve this pack.
    pub mirrors: Vec<String>,
}

/// The unsigned manifest document.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PackManifest {
    pub format_version: u32,
    pub region: String,
    /// RFC 3339 creation timestamp of this manifest.
    pub created_at: String,
    pub entries: Vec<PackEntry>,
    /// Mirror base URLs serving every pack in this region.
    pub mirrors: Vec<String>,
}

/// A manifest together with its Ed25519 signature and public key (hex).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SignedPackManifest {
    pub manifest: PackManifest,
    /// Verifying key, 32 bytes hex.
    pub public_key: String,
    /// Ed25519 signature over the canonical manifest payload, 64 bytes hex.
    pub signature: String,
}

/// Manifest handling failures.
#[derive(Debug, Error)]
pub enum ManifestError {
    #[error("invalid hex encoding: {0}")]
    InvalidHex(String),
    #[error("invalid key or signature length: {0}")]
    InvalidLength(String),
    #[error("signature verification failed")]
    SignatureMismatch,
    #[error("sha256 mismatch: expected {expected}, actual {actual}")]
    Sha256Mismatch { expected: String, actual: String },
    #[error("invalid expected sha256 encoding")]
    Sha256BadEncoding,
    #[error("json error: {0}")]
    Json(String),
}

/// Canonical bytes that are signed: the serde JSON serialization of the
/// manifest (struct field order, no whitespace — deterministic for a given
/// manifest value).
pub fn canonical_payload(manifest: &PackManifest) -> Result<Vec<u8>, ManifestError> {
    serde_json::to_vec(manifest).map_err(|e| ManifestError::Json(e.to_string()))
}

/// Signs `manifest` with `signing_key`, producing a [`SignedPackManifest`].
pub fn sign_manifest(
    manifest: PackManifest,
    signing_key: &SigningKey,
) -> Result<SignedPackManifest, ManifestError> {
    let payload = canonical_payload(&manifest)?;
    let signature = signing_key.sign(&payload);
    Ok(SignedPackManifest {
        manifest,
        public_key: hex::encode(signing_key.verifying_key().to_bytes()),
        signature: hex::encode(signature.to_bytes()),
    })
}

/// Verifies a signed manifest against `verifying_key`.
///
/// This only proves the manifest contents are authentic; callers must still
/// run [`verify_sha256`] against each downloaded pack.
pub fn verify_manifest(
    signed: &SignedPackManifest,
    verifying_key: &VerifyingKey,
) -> Result<(), ManifestError> {
    let sig_bytes = hex::decode(&signed.signature)
        .map_err(|e| ManifestError::InvalidHex(format!("signature: {e}")))?;
    let sig = Signature::from_slice(&sig_bytes)
        .map_err(|_| ManifestError::InvalidLength("signature must be 64 bytes".into()))?;
    let payload = canonical_payload(&signed.manifest)?;
    verifying_key
        .verify(&payload, &sig)
        .map_err(|_| ManifestError::SignatureMismatch)
}

/// Verifies `bytes` against the expected lowercase-or-uppercase hex SHA-256.
pub fn verify_sha256(bytes: &[u8], expected_hex: &str) -> Result<(), ManifestError> {
    let expected =
        hex::decode(expected_hex.trim()).map_err(|_| ManifestError::Sha256BadEncoding)?;
    if expected.len() != 32 {
        return Err(ManifestError::Sha256BadEncoding);
    }
    let actual = Sha256::digest(bytes);
    if actual.as_slice() == expected.as_slice() {
        Ok(())
    } else {
        Err(ManifestError::Sha256Mismatch {
            expected: expected_hex.trim().to_ascii_lowercase(),
            actual: hex::encode(actual),
        })
    }
}

/// Parses a 32-byte Ed25519 signing key from hex.
pub fn signing_key_from_hex(hex_str: &str) -> Result<SigningKey, ManifestError> {
    let bytes = hex::decode(hex_str.trim())
        .map_err(|e| ManifestError::InvalidHex(format!("signing key: {e}")))?;
    let seed: [u8; 32] = bytes
        .try_into()
        .map_err(|_| ManifestError::InvalidLength("signing key must be 32 bytes".into()))?;
    Ok(SigningKey::from_bytes(&seed))
}

/// Parses a 32-byte Ed25519 verifying key from hex.
pub fn verifying_key_from_hex(hex_str: &str) -> Result<VerifyingKey, ManifestError> {
    let bytes = hex::decode(hex_str.trim())
        .map_err(|e| ManifestError::InvalidHex(format!("public key: {e}")))?;
    let bytes: [u8; 32] = bytes
        .try_into()
        .map_err(|_| ManifestError::InvalidLength("public key must be 32 bytes".into()))?;
    VerifyingKey::from_bytes(&bytes).map_err(|e| ManifestError::InvalidLength(e.to_string()))
}

/// Generates a fresh Ed25519 signing key from OS entropy.
pub fn generate_signing_key() -> Result<SigningKey, ManifestError> {
    let mut seed = [0u8; 32];
    getrandom::fill(&mut seed).map_err(|e| ManifestError::Json(format!("entropy failure: {e}")))?;
    Ok(SigningKey::from_bytes(&seed))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_manifest() -> PackManifest {
        PackManifest {
            format_version: MANIFEST_FORMAT_VERSION,
            region: "us-district-of-columbia".into(),
            created_at: "2026-12-08T00:00:00Z".into(),
            mirrors: vec!["https://mirror.example.com/opentrail".into()],
            entries: vec![PackEntry {
                id: "dc-base".into(),
                region: "us-district-of-columbia".into(),
                kind: "pmtiles".into(),
                filename: "base.pmtiles".into(),
                size_bytes: 1234,
                sha256: "0".repeat(64),
                built_at: "2026-12-08T00:00:00Z".into(),
                mirrors: vec!["https://mirror.example.com/opentrail".into()],
            }],
        }
    }

    #[test]
    fn sign_and_verify_round_trip() {
        let key = generate_signing_key().expect("entropy");
        let signed = sign_manifest(sample_manifest(), &key).expect("sign");
        verify_manifest(&signed, &key.verifying_key()).expect("verify");
    }

    #[test]
    fn tampered_manifest_fails_verification() {
        let key = generate_signing_key().unwrap();
        let mut signed = sign_manifest(sample_manifest(), &key).unwrap();
        // Tamper with a signed field.
        signed.manifest.entries[0].size_bytes = 9999;
        assert!(matches!(
            verify_manifest(&signed, &key.verifying_key()),
            Err(ManifestError::SignatureMismatch)
        ));

        // Tamper with the signature bytes themselves.
        let mut signed = sign_manifest(sample_manifest(), &key).unwrap();
        let first_sig_char = signed.signature.chars().next().unwrap();
        let flipped = if first_sig_char == '0' { '1' } else { '0' };
        signed.signature = flipped.to_string() + &signed.signature[1..];
        assert!(verify_manifest(&signed, &key.verifying_key()).is_err());
    }

    #[test]
    fn wrong_key_fails_verification() {
        let key = generate_signing_key().unwrap();
        let other = generate_signing_key().unwrap();
        let signed = sign_manifest(sample_manifest(), &key).unwrap();
        assert!(matches!(
            verify_manifest(&signed, &other.verifying_key()),
            Err(ManifestError::SignatureMismatch)
        ));
    }

    #[test]
    fn canonical_payload_is_deterministic() {
        let m = sample_manifest();
        assert_eq!(
            canonical_payload(&m).unwrap(),
            canonical_payload(&m).unwrap()
        );
    }

    #[test]
    fn sha256_verification_and_mismatch_detection() {
        let data = b"open trail data pack";
        let digest = hex::encode(Sha256::digest(data));
        assert!(verify_sha256(data, &digest).is_ok());
        assert!(verify_sha256(data, &digest.to_uppercase()).is_ok());

        // Flip a bit in the data.
        let mut flipped = *data;
        flipped[0] ^= 0x01;
        let err = verify_sha256(&flipped, &digest).unwrap_err();
        assert!(matches!(err, ManifestError::Sha256Mismatch { .. }));

        // Bad hex / wrong length.
        assert!(matches!(
            verify_sha256(data, "zz"),
            Err(ManifestError::Sha256BadEncoding)
        ));
        assert!(matches!(
            verify_sha256(data, "abcd"),
            Err(ManifestError::Sha256BadEncoding)
        ));
    }

    #[test]
    fn key_hex_round_trip() {
        let key = generate_signing_key().unwrap();
        let hex_str = hex::encode(key.to_bytes());
        let restored = signing_key_from_hex(&hex_str).unwrap();
        assert_eq!(hex::encode(restored.to_bytes()), hex_str);
        let vk = verifying_key_from_hex(&hex::encode(key.verifying_key().to_bytes())).unwrap();
        assert!(verify_manifest(&sign_manifest(sample_manifest(), &key).unwrap(), &vk).is_ok());
    }
}
