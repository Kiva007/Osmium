#include "MobileTransport.h"
#include <array>
#include <cstdio>
#include <cstring>

using namespace osmium::mobile;
namespace proto = osmium::proto;

namespace {
bool Transfer(MobileTransport& sender, MobileTransport& receiver,
              proto::AppPacketType type, bool encrypted)
{
    const proto::PingPongPayload ping{};
    if (!sender.SendEncrypted(type, &ping, sizeof(ping))) return false;
    std::array<uint8_t, 256> batch{};
    int32_t droppable = 0;
    const auto len = sender.PollRelayOutgoing(batch.data() + 2, batch.size() - 2, &droppable);
    if (len <= 0) return false;
    batch[0] = static_cast<uint8_t>(len);
    batch[1] = static_cast<uint8_t>(len >> 8);
    receiver.PushRelayBatch(batch.data(), len + 2);
    std::vector<uint8_t> plain;
    if (receiver.ReceiveEncrypted(plain, 0) != 1 || plain.size() != sizeof(ping) ||
        plain[0] != static_cast<uint8_t>(type)) return false;
    if (!encrypted) return true;
    // Replayed input must not be accepted a second time.
    receiver.PushRelayBatch(batch.data(), len + 2);
    return receiver.ReceiveEncrypted(plain, 0) == 0;
}
}

int main()
{
    EcdhKeyPair host, client;
    const std::array<uint8_t, 16> token{1}, nonce{2};
    std::array<uint8_t, 32> hostKey{}, hostTag{}, clientKey{}, clientTag{};
    if (!GenerateEcdhP256KeyPair(host) || !GenerateEcdhP256KeyPair(client) ||
        !DeriveSessionMaterial(host, client.pubSpkiDer.data(), client.pubSpkiDer.size(),
            token.data(), nonce.data(), nonce.size(), "A2BC56", hostKey.data(), hostTag.data(), true) ||
        !DeriveSessionMaterial(client, host.pubSpkiDer.data(), host.pubSpkiDer.size(),
            token.data(), nonce.data(), nonce.size(), "a2bc56", clientKey.data(), clientTag.data()) ||
        hostKey != clientKey || hostTag != clientTag) {
        std::fputs("Host and controller derived different session material\n", stderr);
        return 1;
    }
    for (bool encrypted : {true, false}) {
        MobileTransport fromHost, fromClient;
        fromHost.SetHostRole();
        if (!fromHost.EnableRelay(token.data(), "test") || !fromClient.EnableRelay(token.data(), "test") ||
            !fromHost.SetSessionKey(hostKey.data()) || !fromClient.SetSessionKey(clientKey.data())) return 1;
        fromHost.SetEncryptionEnabled(encrypted);
        fromClient.SetEncryptionEnabled(encrypted);
        if (!Transfer(fromClient, fromHost, proto::AppPacketType::Ping, encrypted) ||
            !Transfer(fromHost, fromClient, proto::AppPacketType::Pong, encrypted)) {
            std::fputs("Host and controller could not exchange relay packets\n", stderr);
            return 1;
        }
    }
    return 0;
}
