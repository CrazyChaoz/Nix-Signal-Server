/*
 * End-to-end smoke test for a self-hosted Signal-Server (not part of upstream).
 * SPDX-License-Identifier: AGPL-3.0-only
 *
 * Run with: nix run .#smoketest   (server must be running, see README.md)
 *
 * Exercises every storage backend:
 *   verification session (Redis/DynamoDB, stubbed SMS) -> registration (DynamoDB) -> one-time PQ prekey upload
 *   (DynamoDB + S3 pages) -> prekey fetch (consumes a page entry from S3) -> send message (FoundationDB)
 *   -> receive message over the authenticated WebSocket
 *   -> groups v2 against storage-service (Bigtable): profile key credentials + group auth credentials from the chat
 *   server, create a group with two members, read it back as the second member.
 */

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.net.http.WebSocket;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.Base64;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CompletionStage;
import java.util.concurrent.TimeUnit;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.HexFormat;
import org.signal.libsignal.protocol.ServiceId;
import org.signal.libsignal.zkgroup.ServerPublicParams;
import org.signal.libsignal.zkgroup.auth.AuthCredentialWithPni;
import org.signal.libsignal.zkgroup.auth.AuthCredentialWithPniResponse;
import org.signal.libsignal.zkgroup.auth.ClientZkAuthOperations;
import org.signal.libsignal.zkgroup.groups.ClientZkGroupCipher;
import org.signal.libsignal.zkgroup.groups.GroupSecretParams;
import org.signal.libsignal.zkgroup.groups.UuidCiphertext;
import org.signal.libsignal.zkgroup.profiles.ClientZkProfileOperations;
import org.signal.libsignal.zkgroup.profiles.ExpiringProfileKeyCredential;
import org.signal.libsignal.zkgroup.profiles.ExpiringProfileKeyCredentialResponse;
import org.signal.libsignal.zkgroup.profiles.ProfileKey;
import org.signal.libsignal.zkgroup.profiles.ProfileKeyCredentialRequestContext;
import org.signal.storageservice.storage.protos.groups.AccessControl;
import org.signal.storageservice.storage.protos.groups.Group;
import org.signal.storageservice.storage.protos.groups.GroupAttributeBlob;
import org.signal.storageservice.storage.protos.groups.GroupResponse;
import org.signal.storageservice.storage.protos.groups.Member;
import org.whispersystems.textsecuregcm.entities.CreateProfileRequest;
import org.signal.libsignal.protocol.IdentityKey;
import org.signal.libsignal.protocol.ecc.ECKeyPair;
import org.signal.libsignal.protocol.ecc.ECPublicKey;
import org.signal.libsignal.protocol.kem.KEMKeyPair;
import org.signal.libsignal.protocol.kem.KEMKeyType;
import org.signal.libsignal.protocol.kem.KEMPublicKey;
import org.whispersystems.textsecuregcm.entities.AccountAttributes;
import org.whispersystems.textsecuregcm.entities.DeviceActivationRequest;
import org.whispersystems.textsecuregcm.entities.ECPreKey;
import org.whispersystems.textsecuregcm.entities.ECSignedPreKey;
import org.whispersystems.textsecuregcm.entities.IncomingMessage;
import org.whispersystems.textsecuregcm.entities.IncomingMessageList;
import org.whispersystems.textsecuregcm.entities.KEMSignedPreKey;
import org.whispersystems.textsecuregcm.entities.RegistrationRequest;
import org.whispersystems.textsecuregcm.entities.SetKeysRequest;
import org.whispersystems.textsecuregcm.storage.DeviceCapability;
import org.whispersystems.textsecuregcm.util.SystemMapper;

public class SmokeTest {

  private static final String BASE = Optional.ofNullable(System.getenv("SIGNAL_URL")).orElse("http://127.0.0.1:8080");
  private static final String STORAGE = Optional.ofNullable(System.getenv("SIGNAL_STORAGE_URL"))
      .orElse("http://127.0.0.1:8090");
  private static final ObjectMapper MAPPER = SystemMapper.jsonMapper();
  private static final HttpClient HTTP = HttpClient.newHttpClient();
  private static final SecureRandom RANDOM = new SecureRandom();

  record User(String number, String password, UUID aci, ECKeyPair identity, int registrationId) {}

  public static void main(final String[] args) throws Exception {
    final User alice = register(randomNumber());
    final User bob = register(randomNumber());

    // Bob uploads one-time EC + PQ prekeys (PQ keys are stored in S3 pages)
    final List<ECPreKey> ecPreKeys = new ArrayList<>();
    final List<KEMSignedPreKey> pqPreKeys = new ArrayList<>();
    for (int i = 0; i < 5; i++) {
      ecPreKeys.add(new ECPreKey(100 + i, ECKeyPair.generate().getPublicKey()));
      pqPreKeys.add(kemPreKey(200 + i, bob.identity()));
    }
    expect(send("PUT", "/v2/keys?identity=aci", bob, new SetKeysRequest(ecPreKeys, null, pqPreKeys, null)), 204,
        "upload one-time prekeys");

    final JsonNode count = MAPPER.readTree(send("GET", "/v2/keys?identity=aci", bob, null).body());
    check(count.get("count").asInt() == 5 && count.get("pqCount").asInt() == 5, "prekey counts " + count);
    ok("prekey counts: " + count);

    // Alice fetches Bob's prekey bundle (consumes one EC and one PQ prekey)
    final HttpResponse<String> bundle = send("GET", "/v2/keys/" + bob.aci() + "/1", alice, null);
    expect(bundle, 200, "fetch prekey bundle");
    final JsonNode device = MAPPER.readTree(bundle.body()).get("devices").get(0);
    check(device.get("pqPreKey").get("keyId").asInt() >= 200, "got one-time PQ prekey from S3");
    ok("fetched bundle with one-time PQ prekey id " + device.get("pqPreKey").get("keyId").asInt());

    // Bob connects to the websocket first, then Alice sends a message
    final CompletableFuture<byte[]> received = new CompletableFuture<>();
    final WebSocket ws = HTTP.newWebSocketBuilder()
        .header("Authorization", basic(bob.aci().toString(), bob.password()))
        .buildAsync(URI.create(BASE.replaceFirst("^http", "ws") + "/v1/websocket/"), new WebSocket.Listener() {
          private final java.io.ByteArrayOutputStream buf = new java.io.ByteArrayOutputStream();

          @Override
          public CompletionStage<?> onBinary(final WebSocket webSocket, final ByteBuffer data, final boolean last) {
            final byte[] b = new byte[data.remaining()];
            data.get(b);
            buf.writeBytes(b);
            if (last) {
              final byte[] frame = buf.toByteArray();
              buf.reset();
              if (contains(frame, "smoketest-payload".getBytes(StandardCharsets.UTF_8))) {
                received.complete(frame);
              }
            }
            webSocket.request(1);
            return null;
          }
        }).get(10, TimeUnit.SECONDS);
    ok("bob connected to websocket");

    final byte[] content = ("smoketest-payload-" + UUID.randomUUID()).getBytes(StandardCharsets.UTF_8);
    final IncomingMessageList messages = new IncomingMessageList(
        List.of(new IncomingMessage(1, (byte) 1, bob.registrationId(), content)),
        false, true, System.currentTimeMillis());
    expect(send("PUT", "/v1/messages/" + bob.aci(), alice, messages), 200, "send message");
    ok("alice sent a message to bob");

    received.get(15, TimeUnit.SECONDS);
    ok("bob received the message over the websocket");
    ws.sendClose(WebSocket.NORMAL_CLOSURE, "done").get(5, TimeUnit.SECONDS);

    groups(alice, bob);

    System.out.println("\nSMOKE TEST PASSED");
  }

  // --- groups v2 ------------------------------------------------------------------------------------------------

  private static void groups(final User alice, final User bob) throws Exception {
    final String params = System.getenv("ZKGROUP_SERVER_PUBLIC_PARAMS");
    check(params != null && !params.isBlank(),
        "ZKGROUP_SERVER_PUBLIC_PARAMS not set (it is read from $SIGNAL_STATE_DIR/client-parameters.env)");
    final ServerPublicParams serverPublicParams = new ServerPublicParams(Base64.getDecoder().decode(params.trim()));
    final ClientZkProfileOperations profileOps = new ClientZkProfileOperations(serverPublicParams);
    final ClientZkAuthOperations authOps = new ClientZkAuthOperations(serverPublicParams);

    // Each user commits to a profile key on the chat server
    final ProfileKey aliceProfileKey = setProfile(alice);
    final ProfileKey bobProfileKey = setProfile(bob);
    ok("both users set a versioned profile (profile key commitments)");

    // Alice obtains expiring profile key credentials for herself and for Bob (she knows Bob's profile key)
    final ExpiringProfileKeyCredential aliceCredential = profileKeyCredential(profileOps, alice, alice, aliceProfileKey);
    final ExpiringProfileKeyCredential bobCredential = profileKeyCredential(profileOps, alice, bob, bobProfileKey);
    ok("alice obtained profile key credentials for both members");

    // Alice creates a group on the storage service
    final GroupSecretParams groupSecretParams = GroupSecretParams.generate();
    final ClientZkGroupCipher cipher = new ClientZkGroupCipher(groupSecretParams);
    final String title = "smoketest group " + UUID.randomUUID();

    final Group group = Group.newBuilder()
        .setPublicKey(com.google.protobuf.ByteString.copyFrom(groupSecretParams.getPublicParams().serialize()))
        .setVersion(0)
        .setTitle(com.google.protobuf.ByteString.copyFrom(
            cipher.encryptBlob(GroupAttributeBlob.newBuilder().setTitle(title).build().toByteArray())))
        .setAccessControl(AccessControl.newBuilder()
            .setAttributes(AccessControl.AccessRequired.MEMBER)
            .setMembers(AccessControl.AccessRequired.MEMBER)
            .setAddFromInviteLink(AccessControl.AccessRequired.UNSATISFIABLE))
        .addMembers(member(profileOps, groupSecretParams, aliceCredential, Member.Role.ADMINISTRATOR))
        .addMembers(member(profileOps, groupSecretParams, bobCredential, Member.Role.DEFAULT))
        .build();

    final HttpResponse<byte[]> created = storage("PUT", groupAuth(authOps, alice, groupSecretParams), group.toByteArray());
    check(created.statusCode() == 200, "create group -> HTTP " + created.statusCode() + " "
        + new String(created.body(), StandardCharsets.UTF_8));
    ok("alice created a group with 2 members on the storage service");

    // Bob reads the group with his own group auth credential
    final HttpResponse<byte[]> fetched = storage("GET", groupAuth(authOps, bob, groupSecretParams), null);
    check(fetched.statusCode() == 200, "fetch group as bob -> HTTP " + fetched.statusCode());
    final Group stored = GroupResponse.parseFrom(fetched.body()).getGroup();

    final String decryptedTitle = GroupAttributeBlob.parseFrom(cipher.decryptBlob(stored.getTitle().toByteArray())).getTitle();
    check(title.equals(decryptedTitle), "decrypted title matches");
    final List<UUID> members = new ArrayList<>();
    for (final Member m : stored.getMembersList()) {
      members.add(cipher.decrypt(new UuidCiphertext(m.getUserId().toByteArray())).getRawUUID());
    }
    check(members.contains(alice.aci()) && members.contains(bob.aci()) && members.size() == 2, "members " + members);
    ok("bob fetched the group: title and both members decrypt correctly");

    // A non-member must be rejected
    final User mallory = register(randomNumber());
    final HttpResponse<byte[]> denied = storage("GET", groupAuth(authOps, mallory, groupSecretParams), null);
    check(denied.statusCode() == 403, "non-member fetch should be 403, was " + denied.statusCode());
    ok("non-member is denied access (HTTP 403)");
  }

  private static ProfileKey setProfile(final User user) throws Exception {
    final ProfileKey profileKey = new ProfileKey(randomBytes(32));
    final ServiceId.Aci aci = new ServiceId.Aci(user.aci());
    final CreateProfileRequest request = new CreateProfileRequest(profileKey.getCommitment(aci),
        profileKey.getProfileKeyVersion(aci).serialize(), randomBytes(81), new byte[0], new byte[0], new byte[0],
        false, false, Optional.of(List.of()), new byte[0]);
    expect(send("PUT", "/v1/profile", user, request), 200, "set profile");
    return profileKey;
  }

  private static ExpiringProfileKeyCredential profileKeyCredential(final ClientZkProfileOperations profileOps,
      final User requester, final User target, final ProfileKey targetProfileKey) throws Exception {
    final ServiceId.Aci aci = new ServiceId.Aci(target.aci());
    final ProfileKeyCredentialRequestContext context = profileOps.createProfileKeyCredentialRequestContext(aci,
        targetProfileKey);
    final HttpResponse<String> response = send("GET", "/v1/profile/" + target.aci() + "/"
        + targetProfileKey.getProfileKeyVersion(aci).serialize() + "/"
        + HexFormat.of().formatHex(context.getRequest().serialize())
        + "?credentialType=expiringProfileKey", requester, null);
    expect(response, 200, "fetch profile key credential");
    final JsonNode credential = MAPPER.readTree(response.body()).get("credential");
    check(credential != null && !credential.isNull(), "profile key credential issued");
    return profileOps.receiveExpiringProfileKeyCredential(context,
        new ExpiringProfileKeyCredentialResponse(Base64.getDecoder().decode(credential.asText())));
  }

  private static Member member(final ClientZkProfileOperations profileOps, final GroupSecretParams groupSecretParams,
      final ExpiringProfileKeyCredential credential, final Member.Role role) {
    return Member.newBuilder()
        .setRole(role)
        .setPresentation(com.google.protobuf.ByteString.copyFrom(
            profileOps.createProfileKeyCredentialPresentation(groupSecretParams, credential).serialize()))
        .build();
  }

  /// Basic auth for the storage service's groups API: hex(group public params) : hex(auth credential presentation)
  private static String groupAuth(final ClientZkAuthOperations authOps, final User user,
      final GroupSecretParams groupSecretParams) throws Exception {
    final long today = Instant.now().truncatedTo(ChronoUnit.DAYS).getEpochSecond();
    final HttpResponse<String> response = send("GET",
        "/v1/certificate/auth/group?redemptionStartSeconds=" + today + "&redemptionEndSeconds=" + today, user, null);
    expect(response, 200, "fetch group auth credential");
    final JsonNode body = MAPPER.readTree(response.body());
    final JsonNode first = body.get("credentials").get(0);
    final AuthCredentialWithPni credential = authOps.receiveAuthCredentialWithPniAsServiceId(
        new ServiceId.Aci(user.aci()), new ServiceId.Pni(UUID.fromString(body.get("pni").asText())),
        first.get("redemptionTime").asLong(),
        new AuthCredentialWithPniResponse(Base64.getDecoder().decode(first.get("credential").asText())));
    final String presentation = HexFormat.of()
        .formatHex(authOps.createAuthCredentialPresentation(groupSecretParams, credential).serialize());
    return basic(HexFormat.of().formatHex(groupSecretParams.getPublicParams().serialize()), presentation);
  }

  private static HttpResponse<byte[]> storage(final String method, final String authorization, final byte[] body)
      throws Exception {
    final HttpRequest.Builder b = HttpRequest.newBuilder(URI.create(STORAGE + "/v2/groups"))
        .header("Authorization", authorization)
        .header("Accept", "application/x-protobuf");
    if (body == null) {
      b.method(method, HttpRequest.BodyPublishers.noBody());
    } else {
      b.header("Content-Type", "application/x-protobuf").method(method, HttpRequest.BodyPublishers.ofByteArray(body));
    }
    return HTTP.send(b.build(), HttpResponse.BodyHandlers.ofByteArray());
  }

  private static User register(final String number) throws Exception {
    // 1. verification session (captcha + SMS are stubbed, any code is accepted)
    final JsonNode session = MAPPER.readTree(post("/v1/verification/session", "{\"number\":\"" + number + "\"}"));
    final String id = session.get("id").asText();
    patch("/v1/verification/session/" + id, "{\"captcha\":\"noop.noop.registration.noop\"}");
    post("/v1/verification/session/" + id + "/code", "{\"transport\":\"sms\",\"client\":\"android\"}");
    final JsonNode verified = MAPPER.readTree(put("/v1/verification/session/" + id + "/code", "{\"code\":\"123456\"}"));
    check(verified.get("verified").asBoolean(), "session verified");

    // 2. registration
    final String password = Base64.getEncoder().encodeToString(randomBytes(18));
    final ECKeyPair aciIdentity = ECKeyPair.generate();
    final ECKeyPair pniIdentity = ECKeyPair.generate();
    final int registrationId = 1 + RANDOM.nextInt(16380);

    final AccountAttributes attributes = new AccountAttributes(true, registrationId, 1 + RANDOM.nextInt(16380),
        new byte[0], null, true, DeviceCapability.CAPABILITIES_REQUIRED_FOR_NEW_DEVICES, null)
        .setUnidentifiedAccessKey(randomBytes(16));

    final RegistrationRequest request = new RegistrationRequest(id, null, null, null, null, attributes, true,
        new IdentityKey(aciIdentity.getPublicKey()), new IdentityKey(pniIdentity.getPublicKey()),
        new DeviceActivationRequest(ecSignedPreKey(1, aciIdentity), Optional.of(ecSignedPreKey(2, pniIdentity)),
            kemPreKey(3, aciIdentity), Optional.of(kemPreKey(4, pniIdentity)), Optional.empty(), Optional.empty()));

    final HttpResponse<String> response = send("POST", "/v1/registration",
        new User(number, password, null, aciIdentity, registrationId), request);
    expect(response, 200, "register " + number);
    final UUID aci = UUID.fromString(MAPPER.readTree(response.body()).get("uuid").asText());
    ok("registered " + number + " as " + aci);
    return new User(number, password, aci, aciIdentity, registrationId);
  }

  private static ECSignedPreKey ecSignedPreKey(final long id, final ECKeyPair identity) {
    final ECPublicKey key = ECKeyPair.generate().getPublicKey();
    return new ECSignedPreKey(id, key, identity.getPrivateKey().calculateSignature(key.serialize()));
  }

  private static KEMSignedPreKey kemPreKey(final long id, final ECKeyPair identity) {
    final KEMPublicKey key = KEMKeyPair.generate(KEMKeyType.KYBER_1024).getPublicKey();
    return new KEMSignedPreKey(id, key, identity.getPrivateKey().calculateSignature(key.serialize()));
  }

  // --- tiny HTTP helpers ---------------------------------------------------------------------------------------

  private static HttpResponse<String> send(final String method, final String path, final User auth, final Object body)
      throws Exception {
    final HttpRequest.Builder b = HttpRequest.newBuilder(URI.create(BASE + path))
        .header("Authorization", basic(auth.aci() != null ? auth.aci().toString() : auth.number(), auth.password()))
        .header("Content-Type", "application/json")
        .method(method, body == null
            ? HttpRequest.BodyPublishers.noBody()
            : HttpRequest.BodyPublishers.ofByteArray(MAPPER.writeValueAsBytes(body)));
    return HTTP.send(b.build(), HttpResponse.BodyHandlers.ofString());
  }

  private static String unauth(final String method, final String path, final String json) throws Exception {
    final HttpResponse<String> r = HTTP.send(HttpRequest.newBuilder(URI.create(BASE + path))
        .header("Content-Type", "application/json")
        .method(method, HttpRequest.BodyPublishers.ofString(json)).build(), HttpResponse.BodyHandlers.ofString());
    check(r.statusCode() / 100 == 2, method + " " + path + " -> " + r.statusCode() + " " + r.body());
    return r.body();
  }

  private static String post(final String p, final String j) throws Exception { return unauth("POST", p, j); }
  private static String put(final String p, final String j) throws Exception { return unauth("PUT", p, j); }
  private static String patch(final String p, final String j) throws Exception { return unauth("PATCH", p, j); }

  private static String basic(final String user, final String password) {
    return "Basic " + Base64.getEncoder().encodeToString((user + ":" + password).getBytes(StandardCharsets.UTF_8));
  }

  private static void expect(final HttpResponse<String> r, final int status, final String what) {
    check(r.statusCode() == status, what + " -> HTTP " + r.statusCode() + " " + r.body());
  }

  private static void check(final boolean condition, final String what) {
    if (!condition) {
      System.err.println("FAILED: " + what);
      System.exit(1);
    }
  }

  private static void ok(final String what) {
    System.out.println("ok: " + what);
  }

  private static String randomNumber() {
    // +1 555 01xx-xxxx style fictional numbers would be rejected as invalid; use a valid Austrian mobile range
    return "+43660" + (1000000 + RANDOM.nextInt(8999999));
  }

  private static byte[] randomBytes(final int n) {
    final byte[] b = new byte[n];
    RANDOM.nextBytes(b);
    return b;
  }

  private static boolean contains(final byte[] haystack, final byte[] needle) {
    outer:
    for (int i = 0; i <= haystack.length - needle.length; i++) {
      for (int j = 0; j < needle.length; j++) {
        if (haystack[i + j] != needle[j]) continue outer;
      }
      return true;
    }
    return false;
  }
}
