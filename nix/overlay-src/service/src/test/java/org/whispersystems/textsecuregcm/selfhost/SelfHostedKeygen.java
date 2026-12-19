/*
 * Self-hosting add-on for Signal-Server (not part of upstream).
 * SPDX-License-Identifier: AGPL-3.0-only
 */

package org.whispersystems.textsecuregcm.selfhost;

import com.google.protobuf.ByteString;
import java.security.SecureRandom;
import java.util.Base64;
import org.signal.libsignal.protocol.ecc.ECKeyPair;
import org.signal.libsignal.zkgroup.GenericServerSecretParams;
import org.signal.libsignal.zkgroup.ServerSecretParams;
import org.whispersystems.textsecuregcm.entities.MessageProtos;

/**
 * Generates every cryptographic identity a fresh, independent Signal server needs, so that a self-hosted instance
 * does not share keys with upstream's test configuration.
 * <p>
 * Output is one {@code KEY=VALUE} line per value (values are base64), meant to be parsed by
 * {@code signal-server-init}.
 */
public final class SelfHostedKeygen {

  private static final Base64.Encoder B64 = Base64.getEncoder();

  public static void main(final String[] args) throws Exception {
    // zkgroup params for groups / profiles / auth credentials
    final ServerSecretParams groups = ServerSecretParams.generate();
    print("ZK_GROUPS_SECRET", B64.encodeToString(groups.serialize()));
    print("ZK_GROUPS_PUBLIC", B64.encodeToString(groups.getPublicParams().serialize()));

    // Generic zk params (call links, backup auth, ...)
    for (final String name : new String[]{"ZK_CALLING_PRE_V101", "ZK_CALLING", "ZK_CHAT"}) {
      final GenericServerSecretParams params = GenericServerSecretParams.generate();
      print(name + "_SECRET", B64.encodeToString(params.serialize()));
      print(name + "_PUBLIC", B64.encodeToString(params.getPublicParams().serialize()));
    }

    // Sealed sender ("unidentified delivery"): a trust root and a server certificate signed by it
    final ECKeyPair trustRoot = ECKeyPair.generate();
    final ECKeyPair serverKey = ECKeyPair.generate();

    // Avoid the small IDs upstream has reserved/revoked
    final int keyId = 0x1000 + new SecureRandom().nextInt(0x7fff_0000);

    final byte[] certificate = MessageProtos.ServerCertificate.Certificate.newBuilder()
        .setId(keyId)
        .setKey(ByteString.copyFrom(serverKey.getPublicKey().serialize()))
        .build()
        .toByteArray();

    final byte[] signature = trustRoot.getPrivateKey().calculateSignature(certificate);

    final byte[] signedCertificate = MessageProtos.ServerCertificate.newBuilder()
        .setCertificate(ByteString.copyFrom(certificate))
        .setSignature(ByteString.copyFrom(signature))
        .build()
        .toByteArray();

    print("UD_TRUST_ROOT_PUBLIC", B64.encodeToString(trustRoot.getPublicKey().serialize()));
    print("UD_TRUST_ROOT_PRIVATE", B64.encodeToString(trustRoot.getPrivateKey().serialize()));
    print("UD_CERTIFICATE", B64.encodeToString(signedCertificate));
    print("UD_PRIVATE_KEY", B64.encodeToString(serverKey.getPrivateKey().serialize()));
  }

  private static void print(final String key, final String value) {
    System.out.println(key + "=" + value);
  }
}
