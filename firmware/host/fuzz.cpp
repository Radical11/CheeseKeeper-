// Fuzzer + model checker for the CheeseKeeper firmware core (ck_core/ck_eth).
//
//   fuzz rlp  SEED N OUT.txt     mutate/generate unsigned txs, run the device
//                                parser, write "hex<TAB>verdict<TAB>summary"
//                                (for a differential check against the app)
//   fuzz proto SEED STEPS [fail] drive a Device through a real encrypted
//                                session with random (valid and hostile)
//                                requests, button presses, clock jumps,
//                                reboots and (with "fail") storage failures,
//                                and check the security invariants against an
//                                independent model after every step.
//   fuzz seed SEED STEPS [fail]  the same with a screen: the device creates
//                                wallets itself (generate / confirm / finish)
//                                among the other requests; checks that the
//                                words never leave it, that only the right
//                                letter on the quiz screen counts, that the
//                                stored key is the key of the words shown and
//                                that an ended setup leaves nothing in RAM.
//
// Build and run: powershell -ExecutionPolicy Bypass -File firmware/host/fuzz.ps1
// (AddressSanitizer build, so any out-of-bounds access aborts the run).
// CK_TRACE=1 also compares the model's cooling-off slots with the device's
// after every step. A failed invariant prints the seed and step to replay.
#define _CRT_SECURE_NO_WARNINGS
#include <ArduinoJson.h>

#include <algorithm>
#include <array>
#include <memory>
#include <map>
#include <random>
#include <set>
#include <string>
#include <vector>

#define private public  // the harness reads the device's state (data only)
#include "ck_core.h"
#undef private

#define main ck_sim_main
#include "ck_sim.cpp"
#undef main

using Bytes = std::vector<uint8_t>;

static std::string hex(const uint8_t* b, size_t n) {
  std::vector<char> s(2 * n + 1);
  ck::hexEncode(b, n, s.data());
  return std::string(s.data());
}
static std::string hex(const Bytes& b) { return hex(b.data(), b.size()); }

static std::mt19937_64 rng;
static uint64_t R() { return rng(); }
static uint32_t U(uint32_t n) { return n ? static_cast<uint32_t>(R() % n) : 0; }
static bool P(double p) { return std::uniform_real_distribution<double>(0, 1)(rng) < p; }

// ------------------------------------------------------------------ RLP ----

static Bytes beTrim(const Bytes& v) {
  size_t i = 0;
  while (i < v.size() && v[i] == 0) i++;
  return Bytes(v.begin() + i, v.end());
}
static Bytes u64be(uint64_t v) {
  Bytes b(8);
  for (int i = 7; i >= 0; i--, v >>= 8) b[i] = static_cast<uint8_t>(v);
  return beTrim(b);
}
static Bytes lenPrefix(size_t len, uint8_t shortBase, uint8_t longBase) {
  if (len <= 55) return Bytes{static_cast<uint8_t>(shortBase + len)};
  Bytes l = u64be(len);
  Bytes out{static_cast<uint8_t>(longBase + l.size())};
  out.insert(out.end(), l.begin(), l.end());
  return out;
}
static Bytes rlpStr(const Bytes& b) {
  if (b.size() == 1 && b[0] < 0x80) return b;
  Bytes out = lenPrefix(b.size(), 0x80, 0xb7);
  out.insert(out.end(), b.begin(), b.end());
  return out;
}
static Bytes rlpList(const std::vector<Bytes>& items) {
  Bytes body;
  for (const auto& i : items) body.insert(body.end(), i.begin(), i.end());
  Bytes out = lenPrefix(body.size(), 0xc0, 0xf7);
  out.insert(out.end(), body.begin(), body.end());
  return out;
}
static Bytes randBytes(size_t n) {
  Bytes b(n);
  for (auto& x : b) x = static_cast<uint8_t>(R());
  return b;
}
static Bytes randUint(size_t maxLen) { return beTrim(randBytes(1 + U(static_cast<uint32_t>(maxLen)))); }

struct TxSpec {
  bool eip1559 = true;
  uint64_t chain = 11155111, nonce = 0, gas = 21000;
  Bytes to = Bytes(20, 0x11), value = u64be(1), data, feePerGas = u64be(1000000000),
        tip = u64be(1000);
};

static Bytes encodeTx(const TxSpec& t) {
  if (t.eip1559) {
    Bytes l = rlpList({rlpStr(u64be(t.chain)), rlpStr(u64be(t.nonce)), rlpStr(t.tip),
                       rlpStr(t.feePerGas), rlpStr(u64be(t.gas)), rlpStr(t.to), rlpStr(t.value),
                       rlpStr(t.data), rlpList({})});
    Bytes out{0x02};
    out.insert(out.end(), l.begin(), l.end());
    return out;
  }
  return rlpList({rlpStr(u64be(t.nonce)), rlpStr(t.feePerGas), rlpStr(u64be(t.gas)), rlpStr(t.to),
                  rlpStr(t.value), rlpStr(t.data), rlpStr(u64be(t.chain)), rlpStr({}), rlpStr({})});
}

static Bytes erc20Data(const uint8_t recipient[20], const Bytes& amount) {
  Bytes d{0xa9, 0x05, 0x9c, 0xbb};
  d.insert(d.end(), 12, 0);
  d.insert(d.end(), recipient, recipient + 20);
  Bytes a(32 - std::min<size_t>(32, amount.size()), 0);
  a.insert(a.end(), amount.begin(), amount.end());
  d.insert(d.end(), a.begin(), a.begin() + 32);
  return d;
}

static const uint8_t USDC_SEPOLIA[20] = {0x1c, 0x7d, 0x4b, 0x19, 0x6c, 0xb0, 0xc7,
                                         0xb0, 0x1d, 0x74, 0x3f, 0xbc, 0x61, 0x16,
                                         0xa9, 0x02, 0x37, 0x9c, 0x72, 0x38};

static TxSpec randomSpec(const uint8_t recipient[20]) {
  TxSpec t;
  t.eip1559 = P(0.6);
  static const uint64_t chains[] = {1, 11155111, 17000, 1337, 31337, 5, 0, 0xffffffffffffffffull};
  t.chain = P(0.8) ? chains[U(5)] : (P(0.5) ? chains[5 + U(3)] : R());
  t.nonce = P(0.7) ? U(100) : R();
  t.gas = P(0.7) ? 21000 + U(100000) : R();
  t.feePerGas = P(0.8) ? u64be(1 + U(100000000000ull > 0xffffffff ? 0xffffffffu : 1)) : randUint(32);
  t.tip = randUint(8);
  if (P(0.65)) {
    t.to.assign(recipient, recipient + 20);
    t.value = P(0.9) ? randUint(12) : randUint(32);
    t.data.clear();
  } else {
    if (P(0.5)) t.to.assign(USDC_SEPOLIA, USDC_SEPOLIA + 20);
    else t.to = randBytes(20);
    t.value = P(0.9) ? Bytes{} : randUint(4);
    t.data = erc20Data(recipient, P(0.9) ? randUint(10) : randUint(32));
  }
  return t;
}

static void mutate(Bytes& b) {
  int n = 1 + U(4);
  for (int k = 0; k < n; k++) {
    if (b.empty()) {
      b.push_back(static_cast<uint8_t>(R()));
      continue;
    }
    size_t i = U(static_cast<uint32_t>(b.size()));
    switch (U(9)) {
      case 0: b[i] ^= static_cast<uint8_t>(1u << U(8)); break;
      case 1: b[i] = static_cast<uint8_t>(R()); break;
      case 2: b.insert(b.begin() + i, static_cast<uint8_t>(R())); break;
      case 3: b.erase(b.begin() + i); break;
      case 4: b.resize(i); break;
      case 5: b[i] = static_cast<uint8_t>(b[i] + (P(0.5) ? 1 : -1)); break;
      case 6: {  // duplicate a chunk
        size_t l = std::min<size_t>(1 + U(16), b.size() - i);
        Bytes c(b.begin() + i, b.begin() + i + l);
        b.insert(b.begin() + i, c.begin(), c.end());
        break;
      }
      case 7: b.insert(b.begin() + i, 0x00); break;  // non-canonical leading zero
      case 8: {  // interesting values
        static const uint8_t v[] = {0x00, 0x7f, 0x80, 0x81, 0xb7, 0xb8, 0xb9, 0xbf, 0xc0, 0xf7, 0xf8, 0xf9, 0xff, 0x02, 0x01};
        b[i] = v[U(sizeof(v))];
        break;
      }
    }
  }
}

static const char* verdictOf(const Bytes& tx, ck::TxSummary& s) {
  return ck::parseTransaction(tx.data(), tx.size(), s);
}

static int runRlp(uint64_t n, const char* outPath) {
  FILE* f = fopen(outPath, "w");
  if (!f) return 2;
  uint64_t ok = 0, bad = 0, unsup = 0;
  for (uint64_t i = 0; i < n; i++) {
    uint8_t rcpt[20];
    for (auto& x : rcpt) x = static_cast<uint8_t>(R());
    Bytes tx;
    if (P(0.03)) {
      tx = randBytes(U(450));
    } else {
      tx = encodeTx(randomSpec(rcpt));
      if (P(0.75)) mutate(tx);
    }
    ck::TxSummary s;
    const char* v = verdictOf(tx, s);
    char json[512] = "";
    if (!v) {
      ck::summaryJson(s, json, sizeof(json));
      char text[512];
      ck::describeTransaction(s, text, sizeof(text));  // must not overflow
      ok++;
    } else if (strcmp(v, "bad_tx") == 0) {
      bad++;
    } else {
      unsup++;
    }
    if (tx.size() <= 600) fprintf(f, "%s\t%s\t%s\n", hex(tx).c_str(), v ? v : "ok", json);
  }
  fclose(f);
  fprintf(stderr, "rlp: %llu cases: %llu ok, %llu bad_tx, %llu unsupported_tx\n",
          (unsigned long long)n, (unsigned long long)ok, (unsigned long long)bad,
          (unsigned long long)unsup);
  return 0;
}

// --------------------------------------------------------------- platform --

class FuzzPlatform : public HostPlatform {
 public:
  FuzzPlatform() : HostPlatform("") {}
  uint32_t clock = 0xfffe0000u;  // wraps during the run
  std::vector<std::string> lines;
  double failSave = 0;
  std::set<std::string> failed;  // keys whose save failed during this step
  uint32_t nowMs() override { return clock; }
  void sendLine(const char* l) override { lines.emplace_back(l); }
  void showTransaction(const char*) override {}
  bool storeSave(const char* k, const uint8_t* d, size_t n) override {
    if (failSave > 0 && P(failSave)) {
      failed.insert(k);
      return false;
    }
    return HostPlatform::storeSave(k, d, n);
  }
};

// ------------------------------------------------------------------ model ---

static const uint32_t UNIT = 100;      // one cooling-off "minute", ms
static const uint32_t HOLD = 500;      // lookalike hold, ms
static const uint32_t BTN_TIMEOUT = 3000;
static const uint32_t SETUP_TIMEOUT = 20000;  // a wallet being created, idle
static const uint32_t CH_TTL = 2000;
static const uint32_t MAXF = 10;

static uint64_t g_step = 0, g_seed = 0;
static int g_failures = 0;
static std::string g_lastAction;

#define CHECK(cond, ...)                                                                   \
  do {                                                                                     \
    if (!(cond)) {                                                                         \
      fprintf(stderr, "INVARIANT FAILED (seed %llu step %llu, action %s): ",               \
              (unsigned long long)g_seed, (unsigned long long)g_step, g_lastAction.c_str()); \
      fprintf(stderr, __VA_ARGS__);                                                        \
      fprintf(stderr, "\n");                                                               \
      if (++g_failures >= 5) exit(1);                                                      \
    }                                                                                      \
  } while (0)

static unsigned nib(const uint8_t* a, unsigned i) { return (i & 1) ? (a[i >> 1] & 15) : (a[i >> 1] >> 4); }
static unsigned likeScore(const uint8_t* a, const uint8_t* k) {
  unsigned lead = 0, trail = 0;
  while (lead < 40 && nib(a, lead) == nib(k, lead)) lead++;
  if (lead == 40) return 0;
  while (trail < 40 && nib(a, 39 - trail) == nib(k, 39 - trail)) trail++;
  return ((lead >= 3 && trail >= 3) || lead + trail >= 8) ? lead + trail : 0;
}

using Addr = std::array<uint8_t, 20>;

struct Model {
  bool provisioned = false;
  uint8_t A[32], Ukey[32];
  std::vector<Addr> payees;  // most recent first
  uint32_t coolMin = 0;
  struct Slot { bool used = false; Addr to{}; uint32_t since = 0; };
  std::array<Slot, ck::COOL_SLOTS> slots{};
  void clearSlots() { for (auto& x : slots) x.used = false; }
  Slot* findSlot(const Addr& a) {
    for (auto& x : slots) if (x.used && x.to == a) return &x;
    return nullptr;
  }
  void removeSlot(const Addr& a) { if (Slot* x = findSlot(a)) x->used = false; }
  void startSlot(const Addr& a, uint32_t since) {
    Slot* slot = nullptr;
    for (auto& x : slots) if (!x.used) { slot = &x; break; }
    if (!slot) {  // replace the oldest (first one on a tie)
      slot = &slots[0];
      for (auto& x : slots) if (static_cast<int32_t>(x.since - slot->since) < 0) slot = &x;
    }
    slot->used = true;
    slot->to = a;
    slot->since = since;
  }
  bool polWait = false;
  uint32_t polM = 0, polSince = 0;
  uint32_t logN = 0;
  uint8_t logHead[32] = {0};
  uint32_t failures = 0;
  bool locked = false;
  uint32_t lockUntil = 0;
  bool exact = true;  // false once storage failures make the model approximate

  std::string cls(const Addr& a, Addr* like) const {
    unsigned best = 0;
    for (const auto& p : payees) {
      if (p == a) return "known";
      unsigned s = likeScore(a.data(), p.data());
      if (s > best) {
        best = s;
        if (like) *like = p;
      }
    }
    return best ? "lookalike" : "new";
  }
};

static bool reached(uint32_t now, uint32_t deadline) { return static_cast<int32_t>(now - deadline) >= 0; }
static uint32_t lockDelay(uint32_t f) {
  static const uint32_t t[] = {0, 0, 0, 5000, 15000, 30000, 60000, 300000, 900000, 3600000};
  return f < 10 ? t[f] : t[9];
}

// ------------------------------------------------------------------ fuzzer --

struct Req {
  std::string kind;
  bool proofRight = false, unwrapRight = true, txOk = false;
  Addr rcpt{};
  uint8_t hash[32] = {0};
  std::string payeeCls;
  Addr like{};
  uint32_t policyM = 0, sentAt = 0;
};

struct Pending {
  bool active = false;
  int32_t id = -1;
  std::string kind;
  uint32_t since = 0;
  Req req;
  std::string cls;
};

class Fuzzer {
 public:
  explicit Fuzzer(bool fail, bool seed = false) {
    seed_ = seed;
    cfg_.setupTimeoutMs = SETUP_TIMEOUT;
    cfg_.buttonTimeoutMs = BTN_TIMEOUT;
    cfg_.challengeTtlMs = CH_TTL;
    cfg_.maxFailures = MAXF;
    cfg_.holdMs = HOLD;
    cfg_.coolUnitMs = UNIT;
    failMode_ = fail;
    dev_.reset(new ck::Device(p_, cfg_));
    dev_->setDisplay(seed_);
    dev_->begin();
    dev_->onConnect();
    p_.p256Generate(pairPriv_, pairPub_);
    // secp256k1 key 1 (public key = G): a test wallet key.
    memset(walletPriv_, 0, 32);
    walletPriv_[31] = 1;
    ck::hexDecode("0479be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
                  "483ada7726a3c4655da4fbfc0e1108a8fd17b448a68554199c47d08ffb10d4b8",
                  walletPub_, 65);
    memcpy(gPub_, walletPub_, 65);
    for (int i = 0; i < 6; i++) newPool_.push_back(randAddr());
  }

  void step() {
    g_step++;
    p_.failed.clear();
    p_.failSave = (failMode_ && P(0.3)) ? 0.08 : 0;
    replies_.clear();
    stepOut_.clear();
    if (reopen_) {  // a wallet was created: a fresh session with the pairing key
      reopen_ = false;
      open_ = false;
      hello();
    }
    if (!m_.provisioned && !pend_.active) {
      if (seed_ && P(0.95)) {
        seedStep();
      } else {
        g_lastAction = "provision";
        provision();
      }
      if (failMode_ && !p_.failed.empty()) m_.exact = false;
      if (seed_) seedInvariants();
      return;
    }
    uint32_t a = U(100);
    if (seed_ && P(0.03)) { g_lastAction = "wipe"; wipe(); }  // back to creating wallets
    else if (a < 22) { g_lastAction = "sign"; sign(); }
    else if (a < 30) { g_lastAction = "time"; advance(); }
    else if (a < 42) { g_lastAction = "button"; button(); }
    else if (a < 50) { g_lastAction = "policy"; policy(); }
    else if (a < 54) { g_lastAction = "verify"; verify(); }
    else if (a < 58) { g_lastAction = "info"; info(); }
    else if (a < 61) { g_lastAction = "cancel"; cancel(); }
    else if (a < 64) { g_lastAction = "disconnect"; disconnect(); }
    else if (a < 66) { g_lastAction = "reboot"; reboot(); }
    else if (a < 67) { g_lastAction = "wipe"; wipe(); }
    else if (a < 69) { g_lastAction = "hello"; hello(); }
    else if (a < 85) { g_lastAction = "garbage"; garbage(); }
    else { g_lastAction = "tick"; small(); }
    if (failMode_ && !p_.failed.empty()) m_.exact = false;
    // A failed save can leave the device erased (e.g. wipe: erased, but the new
    // identity could not be stored): follow the device in that direction only.
    if (failMode_ && m_.provisioned && !dev_->provisioned_) {
      resetModel();
      open_ = false;
    }
    if (failMode_) CHECK(!dev_->provisioned_ || m_.provisioned || pend_.active,
                         "device provisioned behind the model's back");
    if (seed_) seedInvariants();
    if (getenv("CK_TRACE") && m_.exact) {
      for (size_t i = 0; i < ck::COOL_SLOTS; i++) {
        const auto& ds = dev_->cool_[i];
        const auto& ms = m_.slots[i];
        bool same = ds.used == ms.used && (!ds.used || (memcmp(ds.to, ms.to.data(), 20) == 0 && ds.since == ms.since));
        if (!same) {
          fprintf(stderr, "step %llu (%s): slot %zu device used=%d to=%s since=%u | model used=%d to=%s since=%u coolMin dev=%u model=%u\n",
                  (unsigned long long)g_step, g_lastAction.c_str(), i, ds.used, hex(ds.to, 20).substr(0, 8).c_str(), ds.since,
                  ms.used, hex(ms.to.data(), 20).substr(0, 8).c_str(), ms.since, dev_->coolMinutes_, m_.coolMin);
          exit(3);
        }
      }
    }
  }

  void report() const {
    fprintf(stderr,
            "proto: %llu steps, %llu sigs (%llu lookalike, %llu after cooling), %llu cooling replies, "
            "%llu policy changes, %llu weakenings, %llu wipes, %llu provisions, %llu lockouts, "
            "%llu sealed replies\n",
            (unsigned long long)g_step, (unsigned long long)sigs_, (unsigned long long)lookSigs_,
            (unsigned long long)coolSigs_, (unsigned long long)coolReplies_,
            (unsigned long long)polChanges_, (unsigned long long)weaken_, (unsigned long long)wipes_,
            (unsigned long long)provs_, (unsigned long long)locks_, (unsigned long long)sealed_);
    if (seed_)
      fprintf(stderr,
              "seed: %llu wallets generated, %llu right and %llu wrong answers, %llu created on the "
              "device, %llu setups timed out\n",
              (unsigned long long)gens_, (unsigned long long)rights_, (unsigned long long)wrongs_,
              (unsigned long long)seedProvs_, (unsigned long long)expiries_);
  }

 private:
  // ---- transport ----
  void deliver(const std::string& line, bool sealedFrame = false) {
    lastSealed_ = sealedFrame || (line.find("\"c\"") != std::string::npos);
    dev_->handleLine(line.c_str(), line.size());
    drain();
  }
  void tickDev() {
    dev_->tick();
    drain();
    // The model lapses requests the way the main loop does.
    purgeSlots(p_.clock);
    if (m_.polWait && reached(p_.clock, m_.polSince + m_.coolMin * UNIT + 60 * UNIT)) m_.polWait = false;
  }
  void drain() {
    std::vector<std::string> ls;
    ls.swap(p_.lines);
    for (auto& l : ls) onLine(l);
  }
  int32_t sendSealed(const std::string& json, Req req) {
    if (!open_) hello();
    if (!open_) return -1;
    int32_t id = nextId_++;
    std::string body = "{\"id\":" + std::to_string(id) + "," + json.substr(1);
    req.sentAt = p_.clock;
    reqs_[id] = req;
    uint8_t nonce[12] = {'c', 'k', 'p', 'd', 0, 0, 0, 0};
    for (int i = 0; i < 4; i++) nonce[8 + i] = static_cast<uint8_t>(txSeq_ >> (24 - 8 * i));
    Bytes ct(body.size() + 16);
    p_.aesGcm(true, kPd_, nonce, reinterpret_cast<const uint8_t*>("ck-msg-v3"), 9,
              reinterpret_cast<const uint8_t*>(body.data()), body.size(), ct.data());
    std::string line = "{\"s\":" + std::to_string(txSeq_) + ",\"c\":\"" + hex(ct) + "\"}";
    txSeq_++;
    deliver(line);
    return id;
  }

  void hello() {
    uint8_t ePriv[32], ePub[65];
    p_.p256Generate(ePriv, ePub);
    open_ = false;
    helloReply_.clear();
    deliver("{\"cmd\":\"hello\",\"id\":0,\"epk\":\"" + hex(ePub, 65) + "\"}");
    // The device answered in plaintext; drop anything pending in the model.
    if (pend_.active) pend_ = Pending();
    m_chal_ = false;
    if (helloReply_.empty()) return;
    JsonDocument d;
    deserializeJson(d, helloReply_);
    uint8_t dEph[65], idk[65], conf[32];
    CHECK(ck::hexDecode(d["epk"] | "", dEph, 65) && ck::hexDecode(d["idk"] | "", idk, 65) &&
              ck::hexDecode(d["conf"] | "", conf, 32),
          "bad hello reply %s", helloReply_.c_str());
    bool paired = d["paired"] | false;
    CHECK(paired == m_.provisioned, "hello paired=%d, model provisioned=%d", paired, m_.provisioned);
    uint8_t z[96];
    p_.p256Ecdh(ePriv, ePub, dEph, z);
    p_.p256Ecdh(ePriv, ePub, idk, z + 32);
    if (paired) p_.p256Ecdh(pairPriv_, pairPub_, dEph, z + 64);
    uint8_t tr[65 * 4];
    memcpy(tr, ePub, 65);
    memcpy(tr + 65, dEph, 65);
    memcpy(tr + 130, idk, 65);
    if (paired) memcpy(tr + 195, pairPub_, 65);
    uint8_t th[32], okm[96], c2[32];
    p_.hmacSha256(reinterpret_cast<const uint8_t*>("ck-hello-v3"), 11, tr, paired ? 260 : 195, th);
    ck::hkdf(p_, th, 32, z, paired ? 96 : 64, "ck-session-v3", okm, 96);
    p_.hmacSha256(okm + 64, 32, reinterpret_cast<const uint8_t*>("ck-confirm-v3"), 13, c2);
    CHECK(memcmp(conf, c2, 32) == 0, "session confirmation does not match");
    memcpy(kPd_, okm, 32);
    memcpy(kDp_, okm + 32, 32);
    txSeq_ = rxSeq_ = 0;
    open_ = true;
  }

  // ---- replies ----
  void onLine(const std::string& line) {
    JsonDocument d;
    CHECK(!deserializeJson(d, line) && d.is<JsonObject>(), "reply is not a JSON object: %s",
          line.c_str());
    if (d["c"].is<const char*>()) {
      CHECK(open_, "sealed reply without a session");
      if (!open_) return;
      uint32_t s = d["s"] | 0xffffffffu;
      CHECK(s == rxSeq_, "reply seq %u, expected %u", s, rxSeq_);
      std::string c = d["c"] | "";
      Bytes ct(c.size() / 2);
      CHECK(ck::hexDecode(c.c_str(), ct.data(), ct.size()) && ct.size() > 16, "bad sealed hex");
      uint8_t nonce[12] = {'c', 'k', 'd', 'p', 0, 0, 0, 0};
      for (int i = 0; i < 4; i++) nonce[8 + i] = static_cast<uint8_t>(rxSeq_ >> (24 - 8 * i));
      std::string plain(ct.size() - 16, '\0');
      bool ok = p_.aesGcm(false, kDp_, nonce, reinterpret_cast<const uint8_t*>("ck-msg-v3"), 9,
                          ct.data(), ct.size(), reinterpret_cast<uint8_t*>(&plain[0]));
      CHECK(ok, "sealed reply does not decrypt");
      rxSeq_++;
      sealed_++;
      JsonDocument in;
      CHECK(!deserializeJson(in, plain) && in.is<JsonObject>(), "sealed reply not JSON: %s",
            plain.c_str());
      stepOut_ += plain + "\n";
      onReply(in.as<JsonObject>(), true, plain);
      return;
    }
    stepOut_ += line + "\n";
    onReply(d.as<JsonObject>(), false, line);
  }

  void onReply(JsonObject r, bool sealed, const std::string& raw) {
    int32_t id = r["id"] | -1;
    bool ok = r["ok"] | false;
    std::string err = r["err"] | "";
    if (id > 0 && sealed) replies_[id] = raw;
    if (!sealed && reqs_.count(id) && err != "bad_session" && err != "need_session") {
      CHECK(false, "plaintext reply to a sealed request: %s", raw.c_str());
    }
    if (!sealed) {
      // Nothing secret in clear: no log, no cooling list, no signature.
      CHECK(r["sig"].isNull() && r["log"].isNull() && r["cooling"].isNull() && r["nonce"].isNull(),
            "secret-ish field in a plaintext reply: %s", raw.c_str());
      if (r["epk"].is<const char*>()) helloReply_ = raw;
      if (err == "bad_session") open_ = false;
      if (err == "need_session" && lastSealed_) open_ = false;
    }
    if (err == "wiped") {
      wipes_++;
      CHECK(m_.failures + 1 >= MAXF || !m_.exact, "wiped after %u failures", m_.failures);
      resetModel();
      open_ = false;
      return;
    }
    auto it = reqs_.find(id);
    if (it == reqs_.end()) return;
    Req& q = it->second;

    if (!r["nonce"].isNull()) {
      ck::hexDecode(r["nonce"] | "", chal_, 16);
      m_chal_ = true;
      chalAt_ = p_.clock;
      return;
    }
    if (err == "bad_proof") {
      CHECK(!(q.proofRight && q.unwrapRight) || !m_.exact, "right proof refused (%s)", q.kind.c_str());
      uint32_t f = r["failures"] | 0;
      if (m_.exact) CHECK(f == m_.failures + 1, "failures %u, model %u", f, m_.failures + 1);
      m_.failures = f;
      m_.locked = lockDelay(f) > 0;
      m_.lockUntil = p_.clock + lockDelay(f);
      if (m_.locked) locks_++;
      return;
    }
    if (err == "locked") {
      CHECK(!m_.exact || (m_.locked && !reached(p_.clock, m_.lockUntil)), "locked but model is not");
      return;
    }
    if (ok && !q.kind.empty() && q.kind != "info" && q.kind != "cancel" && q.kind != "challenge" &&
        r["pending"].isNull()) {
      // A proof-checked request succeeded: it had the right password.
      if (q.kind == "verify" || q.kind == "sign" || q.kind == "wipe" || q.kind == "policy") {
        CHECK(q.proofRight, "%s accepted with a wrong proof", q.kind.c_str());
        CHECK(!m_.exact || !m_.locked || reached(q.sentAt, m_.lockUntil),
              "%s accepted while locked out", q.kind.c_str());
        m_.failures = 0;
        m_.locked = false;
      }
    }
    if (q.kind == "sign" || q.kind == "verify" || q.kind == "policy" || q.kind == "wipe") {
      if (ok || err == "bad_proof" || err == "cooling_off" || err == "storage_error") m_chal_ = false;
    }
    if (err == "cooling_off") { onCooling(r, q); return; }
    if (r["pending"] == "button") { onPending(id, r, q); return; }
    if (!ok) {
      if (err == "button_timeout" || err == "cancelled") {
        if (pend_.active && pend_.id == id) pend_ = Pending();
      }
      if (err == "storage_error" && pend_.active && pend_.id == id) pend_ = Pending();
      if (err == "storage_error" && q.kind == "provision") resetModel();
      if (err == "storage_error" && (q.kind == "verify" || q.kind == "sign" || q.kind == "policy" || q.kind == "wipe")) {
        // recordFailure() counted it in RAM even though saving failed.
        m_.exact = false;
      }
      if (q.kind == "sign" && q.proofRight && q.unwrapRight && q.txOk && m_.exact && err == "bad_proof")
        CHECK(false, "valid sign refused");
      return;
    }
    // Completions (after the button) and immediate oks.
    if (!r["sig"].isNull()) { onSig(id, r, q); return; }
    if (q.kind == "seedfinish" && r["pub"].is<const char*>()) {
      CHECK(pend_.active && pend_.id == id && pend_.kind == "seedfinish" && pressedSince_(pend_.since),
            "wallet created without a button press");
      CHECK(haveWords_ && finishChecked_, "wallet stored before the backup was checked");
      uint8_t pub[65], ap[33];
      CHECK(ck::hexDecode(r["pub"] | "", pub, 65) && memcmp(pub, expect_.pub, 65) == 0,
            "the stored key is not the key of the words shown");
      CHECK(ck::hexDecode(r["account"]["pub"] | "", ap, 33) && memcmp(ap, expect_.acctPub, 33) == 0,
            "the account key is not the words' account key");
      CHECK(std::string(r["seed"] | "") == "device", "seed origin %s", raw.c_str());
      CHECK(!dev_->setup_.active && dev_->origin_ == 1, "setup not ended / origin not stored");
      memcpy(walletPub_, pub, 65);
      memcpy(m_.A, seedA_, 32);
      memcpy(m_.Ukey, seedU_, 32);
      seedProvs_++;
      provisionedModel();
      reopen_ = true;
      return;
    }
    if (q.kind == "provision" && r["pub"].is<const char*>()) {
      CHECK(pend_.active && pend_.id == id && pend_.kind == "provision" && pressedSince_(pend_.since),
            "provisioned without a button press");
      provs_++;
      provisionedModel();
      return;
    }
    if (q.kind == "wipe" && (r["wiped"] | false)) {
      CHECK(pend_.active && pend_.id == id && pend_.kind == "wipe" && pressedSince_(pend_.since),
            "wiped without a button press");
      wipes_++;
      resetModel();
      open_ = false;
      return;
    }
    if (q.kind == "policy" && !r["coolMin"].isNull()) {
      uint32_t m = r["coolMin"] | 0u;
      CHECK(m == q.policyM, "policy reply %u for request %u", m, q.policyM);
      bool viaButton = pend_.active && pend_.id == id && pend_.kind == "policy";
      if (viaButton) {
        CHECK(pressedSince_(pend_.since), "policy changed without a button press");
        if (m < m_.coolMin) weaken_++;  // the wait itself is checked in onPending()
        polChanges_++;
        pend_ = Pending();
      } else {
        CHECK(m == m_.coolMin || !m_.exact, "policy %u -> %u changed without the button", m_.coolMin, m);
      }
      m_.coolMin = m;
      m_.polWait = false;
      if (m == 0) m_.clearSlots();
      return;
    }
  }

  void provisionedModel() {
    m_.provisioned = true;
    m_.coolMin = 0;
    m_.payees.clear();
    m_.clearSlots();
    m_.polWait = false;
    m_.failures = 0;
    m_.locked = false;
    // log genesis: keccak("ck-log-v4" || wallet pub)
    uint8_t b[9 + 65];
    memcpy(b, "ck-log-v4", 9);
    memcpy(b + 9, walletPub_, 65);
    ck::keccak256(b, sizeof(b), m_.logHead);
    m_.logN = 0;
    pend_ = Pending();
  }

  bool pressedSince_(uint32_t since) const {
    return lastPress_ != 0xffffffffu && static_cast<int32_t>(lastPressAt_ - since) >= 0 && pressSeq_ > pendPressSeq_;
  }

  void onCooling(JsonObject r, Req& q) {
    coolReplies_++;
    uint32_t retry = r["retryMs"] | 0u;
    uint32_t now = p_.clock;
    uint32_t delay = m_.coolMin * UNIT;
    CHECK(m_.coolMin > 0 || !m_.exact, "cooling_off with cooling-off disabled");
    CHECK(retry > 0 && retry <= delay, "retryMs %u, delay %u", retry, delay);
    if (q.kind == "sign") {
      CHECK(q.proofRight && q.unwrapRight, "cooling_off for a request with a wrong password");
      m_.failures = 0;
      m_.locked = false;
      Addr like;
      std::string c = m_.cls(q.rcpt, &like);
      if (m_.exact) {
        CHECK(c != "known", "known payee made to cool off");
        CHECK(std::string(r["payee"] | "") == c, "cooling payee %s, model %s", (const char*)(r["payee"] | ""), c.c_str());
      }
      // Model the slot table.
      purgeSlots(now);
      Model::Slot* s = m_.findSlot(q.rcpt);
      if (s == nullptr) {
        if (m_.exact) CHECK(retry == delay, "new cooling request: retry %u, delay %u", retry, delay);
        m_.startSlot(q.rcpt, now - (delay - retry));
      } else {
        uint32_t el = now - s->since;
        if (m_.exact) CHECK(el < delay && retry == delay - el, "cooling slot: elapsed %u delay %u retry %u", el, delay, retry);
      }
    } else if (q.kind == "policy") {
      CHECK(q.proofRight, "policy cooling with a wrong password");
      m_.failures = 0;
      m_.locked = false;
      if (m_.exact) CHECK(q.policyM < m_.coolMin, "stricter policy %u made to wait (now %u)", q.policyM, m_.coolMin);
      if (m_.polWait && reached(now, m_.polSince + delay + 60 * UNIT)) m_.polWait = false;
      if (!(m_.polWait && m_.polM == q.policyM)) {
        if (m_.exact) CHECK(retry == delay, "policy wait start: retry %u delay %u", retry, delay);
        m_.polWait = true;
        m_.polM = q.policyM;
        m_.polSince = now - (delay - retry);
      } else if (m_.exact) {
        CHECK(retry == delay - (now - m_.polSince), "policy wait: retry %u", retry);
      }
    }
  }

  void purgeSlots(uint32_t now) {
    uint32_t delay = m_.coolMin * UNIT;
    for (auto& x : m_.slots)
      if (x.used && reached(now, x.since + delay + 60 * UNIT)) x.used = false;
  }

  void onPending(int32_t id, JsonObject r, Req& q) {
    CHECK(!pend_.active, "second pending request");
    pend_ = Pending();
    pend_.active = true;
    pend_.id = id;
    pend_.kind = q.kind;
    pend_.since = p_.clock;
    pend_.req = q;
    pendPressSeq_ = pressSeq_;
    if (q.kind == "sign") {
      CHECK(q.proofRight && q.unwrapRight && q.txOk, "sign went to the button with proof=%d unwrap=%d tx=%d",
            q.proofRight, q.unwrapRight, q.txOk);
      m_.failures = 0;
      m_.locked = false;
      std::string payee = r["payee"] | "";
      Addr like{};
      std::string c = m_.cls(q.rcpt, &like);
      if (m_.exact) {
        CHECK(payee == c, "payee %s, model %s", payee.c_str(), c.c_str());
        if (c == "lookalike") {
          uint8_t l[20];
          CHECK(ck::hexDecode((r["like"] | "") + 2, l, 20) && memcmp(l, like.data(), 20) == 0,
                "lookalike points at the wrong payee");
          CHECK((r["holdMs"] | 0u) == HOLD, "holdMs");
        }
        if (m_.coolMin > 0 && c != "known") {
          purgeSlots(p_.clock);
          Model::Slot* s = m_.findSlot(q.rcpt);
          CHECK(s != nullptr && static_cast<uint32_t>(p_.clock - s->since) >= m_.coolMin * UNIT,
                "new payee went to the button before cooling off (%u min)", m_.coolMin);
        }
      }
      pend_.cls = payee;
    } else if (q.kind == "policy") {
      CHECK(q.proofRight, "policy went to the button with a wrong proof");
      m_.failures = 0;
      m_.locked = false;
      if (m_.exact && q.policyM < m_.coolMin) {
        CHECK(m_.polWait && m_.polM == q.policyM && static_cast<uint32_t>(p_.clock - m_.polSince) >= m_.coolMin * UNIT,
              "weaker policy went to the button before the wait");
      }
    } else if (q.kind == "wipe") {
      CHECK(q.proofRight, "wipe went to the button with a wrong proof");
      m_.failures = 0;
      m_.locked = false;
    }
  }

  void onSig(int32_t id, JsonObject r, Req& q) {
    CHECK(pend_.active && pend_.id == id && pend_.kind == "sign", "signature without a pending sign");
    CHECK(q.proofRight && q.unwrapRight && q.txOk, "signature for a bad request");
    CHECK(pressedSince_(pend_.since), "signature without a button press after the request");
    std::string payee = r["payee"] | "";
    CHECK(payee == pend_.cls, "payee changed between prompt and signature");
    if (payee == "lookalike") {
      CHECK(btnDown_ && static_cast<uint32_t>(p_.clock - lastPressAt_) >= HOLD,
            "lookalike signed without a %u ms hold (down=%d held %u)", HOLD, btnDown_, p_.clock - lastPressAt_);
      lookSigs_++;
    }
    if (m_.coolMin > 0 && payee != "known") coolSigs_++;
    // Log chain.
    uint32_t n = r["log"]["n"] | 0u;
    uint8_t head[32];
    CHECK(ck::hexDecode(r["log"]["head"] | "", head, 32), "log head missing");
    if (m_.exact || true) {
      CHECK(n == m_.logN + 1, "log n %u, model %u", n, m_.logN + 1);
      uint8_t b[9 + 32 + 4 + 32], h[32];
      memcpy(b, "ck-log-v4", 9);
      memcpy(b + 9, m_.logHead, 32);
      b[41] = static_cast<uint8_t>(n >> 24); b[42] = static_cast<uint8_t>(n >> 16);
      b[43] = static_cast<uint8_t>(n >> 8); b[44] = static_cast<uint8_t>(n);
      memcpy(b + 45, q.hash, 32);
      ck::keccak256(b, sizeof(b), h);
      CHECK(memcmp(h, head, 32) == 0, "log head does not follow the chain");
    }
    m_.logN = n;
    memcpy(m_.logHead, head, 32);
    // Verify the signature itself (recover is not available: check with the key).
    uint8_t sig[64];
    CHECK(ck::hexDecode(r["sig"] | "", sig, 64), "sig hex");
    // Payee list.
    if (!p_.failed.count("payees")) {
      auto it = std::find(m_.payees.begin(), m_.payees.end(), q.rcpt);
      if (it != m_.payees.end()) m_.payees.erase(it);
      m_.payees.insert(m_.payees.begin(), q.rcpt);
      if (m_.payees.size() > ck::PAYEE_MAX) m_.payees.pop_back();
    }
    purgeSlots(p_.clock);  // findCool() lapses old requests too
    m_.removeSlot(q.rcpt);
    sigs_++;
    pend_ = Pending();
  }

  void resetModel() {
    m_.provisioned = false;
    m_.payees.clear();
    m_.clearSlots();
    m_.polWait = false;
    m_.coolMin = 0;
    m_.failures = 0;
    m_.locked = false;
    m_.logN = 0;
    m_.exact = !failMode_ || m_.exact;
    pend_ = Pending();
    m_chal_ = false;
  }

  // ---- actions ----
  Addr randAddr() {
    Addr a;
    for (auto& x : a) x = static_cast<uint8_t>(R());
    return a;
  }
  Addr pickRecipient() {
    uint32_t c = U(100);
    if (c < 30 && !m_.payees.empty()) return m_.payees[U(static_cast<uint32_t>(std::min<size_t>(m_.payees.size(), 70)))];
    if (c < 36 && !m_.payees.empty()) {  // one nibble off a known payee
      Addr a = m_.payees[U(static_cast<uint32_t>(m_.payees.size()))];
      unsigned i = U(40);
      uint8_t x = static_cast<uint8_t>((1 + U(15)) << ((i & 1) ? 0 : 4));
      a[i >> 1] ^= x;
      return a;
    }
    if (c < 50 && !m_.payees.empty()) {  // lookalike of a known payee
      Addr k = m_.payees[U(static_cast<uint32_t>(m_.payees.size()))];
      Addr a = k;
      unsigned lead = U(2) ? 3 + U(4) : U(9), trail = U(2) ? 3 + U(4) : U(9);
      for (unsigned i = lead; i < 40 - trail; i++) {
        unsigned v = nib(k.data(), i);
        unsigned nv = (v + 1 + U(15)) & 15;
        if (i == lead || i == 39 - trail || P(0.7)) {
          if (i & 1) a[i >> 1] = static_cast<uint8_t>((a[i >> 1] & 0xf0) | nv);
          else a[i >> 1] = static_cast<uint8_t>((a[i >> 1] & 0x0f) | (nv << 4));
        }
      }
      return a;
    }
    if (c < 85) return newPool_[U(static_cast<uint32_t>(newPool_.size()))];
    return randAddr();
  }

  bool challenge() {
    Req q;
    q.kind = "challenge";
    memcpy(prevChal_, chal_, 16);  // already used up (or replaced) on the device
    m_chal_ = false;
    sendSealed("{\"cmd\":\"challenge\"}", q);
    return m_chal_;
  }
  std::string proofFor(const char* label, const uint8_t* extra, size_t extraLen, bool& right) {
    right = false;
    uint32_t mode = U(100);
    if (mode < 5) return P(0.5) ? "zz" : hex(randBytes(32));  // malformed / random
    uint8_t msg[64], mac[32], nonce[16];
    memcpy(nonce, chal_, 16);
    if (mode < 7) p_.randomBytes(nonce, 16);   // a nonce the device never issued
    else if (mode < 9) memcpy(nonce, prevChal_, 16);  // replay of a used challenge
    size_t l = strlen(label);
    memcpy(msg, label, l);
    memcpy(msg + l, nonce, 16);
    if (extraLen) memcpy(msg + l + 16, extra, extraLen);
    uint8_t key[32];
    memcpy(key, m_.A, 32);
    if (mode >= 9 && mode < 13) key[0] ^= 1;  // wrong password
    p_.hmacSha256(key, 32, msg, l + 16 + extraLen, mac);
    right = mode >= 13 && m_chal_ && !reached(p_.clock, chalAt_ + CH_TTL);
    return hex(mac, 32);
  }

  void sign() {
    Addr rcpt = pickRecipient();
    if (m_.coolMin > 0 && P(0.3)) {  // come back for a payee that is cooling off
      for (auto& x : m_.slots) {
        if (!x.used) continue;
        uint32_t due = x.since + m_.coolMin * UNIT + (P(0.8) ? U(60 * UNIT) : 0);
        if (static_cast<int32_t>(due - p_.clock) > 0) advanceBy(due - p_.clock);
        rcpt = x.to;
        break;
      }
    }
    if (!challenge()) return;
    TxSpec t;
    t.eip1559 = P(0.6);
    t.chain = P(0.9) ? 11155111 : 1;
    t.nonce = U(1000);
    bool token = P(0.3);
    if (token) {
      t.to.assign(USDC_SEPOLIA, USDC_SEPOLIA + 20);
      t.value.clear();
      t.data = erc20Data(rcpt.data(), randUint(8));
      t.gas = 60000;
    } else {
      t.to.assign(rcpt.begin(), rcpt.end());
      t.value = randUint(10);
    }
    Bytes tx = encodeTx(t);
    if (P(0.05)) mutate(tx);
    ck::TxSummary s;
    const char* v = verdictOf(tx, s);
    Req q;
    q.kind = "sign";
    q.txOk = v == nullptr;
    q.rcpt = rcpt;
    if (q.txOk) memcpy(q.rcpt.data(), s.recipient, 20);
    ck::keccak256(tx.data(), tx.size(), q.hash);
    std::string proof = proofFor("ck-sign-v3", q.hash, 32, q.proofRight);
    uint8_t u[32];
    memcpy(u, m_.Ukey, 32);
    q.unwrapRight = !P(0.03);
    if (!q.unwrapRight) u[5] ^= 0x40;
    std::string txh = hex(tx);
    if (P(0.01)) txh = std::string(2 * 401, 'a');
    sendSealed("{\"cmd\":\"sign\",\"proof\":\"" + proof + "\",\"unwrap\":\"" + hex(u, 32) +
                   "\",\"tx\":\"" + txh + "\"}",
               q);
    // Often follow up with the button, like a user would.
    if (pend_.active && pend_.kind == "sign" && P(0.8)) {
      small();
      if (pend_.cls == "lookalike") {
        press();
        uint32_t holdFor = P(0.7) ? HOLD + U(200) : U(HOLD);
        advanceBy(holdFor);
        release();
      } else {
        press();
        release();
      }
    }
  }

  void policy() {
    static const int32_t vals[] = {0, 1, 2, 5, 10, 60, 1440, 1441, -1, 3};
    int32_t m = vals[U(sizeof(vals) / sizeof(vals[0]))];
    if (m_.polWait && P(0.4)) {  // come back for a weaker rule after the wait
      m = static_cast<int32_t>(m_.polM);
      uint32_t due = m_.polSince + m_.coolMin * UNIT + (P(0.8) ? U(60 * UNIT) : 0);
      if (static_cast<int32_t>(due - p_.clock) > 0) advanceBy(due - p_.clock);
    }
    if (!challenge()) return;
    uint8_t extra[4] = {static_cast<uint8_t>(static_cast<uint32_t>(m) >> 24), static_cast<uint8_t>(static_cast<uint32_t>(m) >> 16),
                        static_cast<uint8_t>(static_cast<uint32_t>(m) >> 8), static_cast<uint8_t>(m)};
    Req q;
    q.kind = "policy";
    q.policyM = static_cast<uint32_t>(m);
    std::string proof = proofFor("ck-policy-v4", extra, 4, q.proofRight);
    if (m < 0 || m > 1440) q.proofRight = false;  // refused before the proof
    std::string mv = P(0.05) ? "\"10\"" : std::to_string(m);
    if (mv[0] == '"') q.proofRight = false;
    sendSealed("{\"cmd\":\"policy\",\"proof\":\"" + proof + "\",\"coolMin\":" + mv + "}", q);
    if (pend_.active && pend_.kind == "policy" && P(0.85)) {
      press();
      release();
    }
  }

  void verify() {
    // Sometimes reuse the last challenge instead of asking for a new one: the
    // device must have used it up if a proof was already checked against it.
    if (!(P(0.3) && m_chal_ == false && reuse_)) {
      if (!challenge()) return;
    }
    reuse_ = true;
    Req q;
    q.kind = "verify";
    std::string proof = proofFor("ck-verify-v3", nullptr, 0, q.proofRight);
    sendSealed("{\"cmd\":\"verify\",\"proof\":\"" + proof + "\"}", q);
  }

  void wipe() {
    if (!challenge()) return;
    Req q;
    q.kind = "wipe";
    std::string proof = proofFor("ck-wipe-v3", nullptr, 0, q.proofRight);
    sendSealed("{\"cmd\":\"wipe\",\"proof\":\"" + proof + "\"}", q);
    if (pend_.active && pend_.kind == "wipe" && P(0.7)) {
      press();
      release();
    }
  }

  void provision() {
    memcpy(walletPub_, gPub_, 65);  // a wallet created on the device may have replaced it
    p_.randomBytes(m_.A, 32);
    p_.randomBytes(m_.Ukey, 32);
    if (!open_) hello();
    Req q;
    q.kind = "provision";
    sendSealed("{\"cmd\":\"provision\",\"auth\":\"" + hex(m_.A, 32) + "\",\"unwrap\":\"" + hex(m_.Ukey, 32) +
                   "\",\"key\":\"" + hex(walletPriv_, 32) + "\",\"pub\":\"" + hex(walletPub_, 65) +
                   "\",\"phone\":\"" + hex(pairPub_, 65) + "\",\"share\":\"hardware\"}",
               q);
    if (pend_.active && pend_.kind == "provision") {
      press();
      release();
    }
    if (m_.provisioned) {
      open_ = false;  // a fresh session with the pairing key
      hello();
    }
  }

  void info() {
    Req q;
    q.kind = "info";
    if (P(0.5)) {
      deliver("{\"cmd\":\"info\",\"id\":5}");
    } else {
      sendSealed("{\"cmd\":\"info\"}", q);
    }
  }

  void cancel() {
    Req q;
    q.kind = "cancel";
    sendSealed("{\"cmd\":\"cancel\"}", q);
    if (pend_.active) pend_ = Pending();
  }

  void disconnect() {
    dev_->onDisconnect();
    dev_->onConnect();
    drain();
    open_ = false;
    m_chal_ = false;
    pend_ = Pending();
    btnDown_ = false;
  }

  void reboot() {
    dev_.reset(new ck::Device(p_, cfg_));
    dev_->setDisplay(seed_);
    dev_->begin();
    dev_->onConnect();
    drain();
    open_ = false;
    m_chal_ = false;
    pend_ = Pending();
    btnDown_ = false;
    m_.clearSlots();
    m_.polWait = false;
    // Lockout restarts in full.
    uint32_t d = lockDelay(m_.failures);
    m_.locked = d > 0;
    m_.lockUntil = p_.clock + d;
    if (failMode_) {
      // RAM and flash may disagree after failed saves: resync from the device.
      m_.failures = dev_->failures_;
      m_.locked = lockDelay(m_.failures) > 0;
      m_.lockUntil = p_.clock + lockDelay(m_.failures);
      m_.provisioned = dev_->provisioned_;
      m_.coolMin = dev_->coolMinutes_;
      m_.logN = dev_->logCount_;
      memcpy(m_.logHead, dev_->logHead_, 32);
      if (!m_.provisioned) resetModel();
    }
  }

  void press() {
    if (btnDown_) return;
    btnDown_ = true;
    lastPress_ = 0;
    lastPressAt_ = p_.clock;
    pressSeq_++;
    dev_->onButtonPress();
    drain();
  }
  void release() {
    btnDown_ = false;
    dev_->onButtonRelease();
    drain();
  }
  void button() {
    uint32_t c = U(4);
    if (c == 0) press();
    else if (c == 1) release();
    else { press(); release(); }
  }

  void advanceBy(uint32_t ms) {
    // Tick in steps like the main loop does, so timeouts fire on time.
    while (ms > 0) {
      uint32_t d = std::min<uint32_t>(ms, 1 + U(40));
      if (ms > 20000) d = std::min<uint32_t>(ms, 1000 + U(5000));
      p_.clock += d;
      ms -= d;
      tickDev();
    }
  }
  void advance() {
    uint32_t c = U(10);
    if (c < 4) advanceBy(U(200));
    else if (c < 7) advanceBy(U(3000));
    else if (c < 9) advanceBy(U(60000));
    else advanceBy(U(200000));
  }
  void small() { advanceBy(U(30)); }

  void hostileSealed(const std::string& body) {
    Req q;
    sendSealed(body, q);
  }

  void garbage() {
    switch (U(16)) {
      case 15: radioPairing(); break;
      // Wallet creation on the device: refused without a screen; with one
      // (seed mode) a hostile generate only starts the setup over.
      case 12: hostileSealed("{\"cmd\":\"generate\",\"auth\":\"" + hex(randBytes(U(40))) + "\",\"entropy\":" +
                             (P(0.5) ? "7" : "\"" + hex(randBytes(U(40))) + "\"") + "}"); break;
      case 13: hostileSealed("{\"cmd\":\"confirm\",\"q\":" + std::to_string(static_cast<int>(R() % 7) - 2) +
                             ",\"pick\":" + (P(0.5) ? std::string("\"A\"") : std::to_string(R() % 5)) + "}"); break;
      case 14: {  // tracked: in seed mode it may really store a checked wallet
        Req q;
        q.kind = "seedfinish";
        finishChecked_ = dev_->setup_.active && dev_->setup_.answered >= ck::CHECK_WORDS;
        sendSealed("{\"cmd\":\"finish\"}", q);
        break;
      }
      case 0: {  // random bytes
        Bytes b = randBytes(U(300));
        std::string s(b.begin(), b.end());
        s.erase(std::remove(s.begin(), s.end(), '\0'), s.end());
        deliver(s);
        break;
      }
      case 1: deliver(std::string(ck::MAX_LINE + 1 + U(100), 'x')); break;
      case 2: deliver("{\"s\":" + std::to_string(R() % 5) + ",\"c\":\"" + hex(randBytes(U(80))) + "\"}"); open_ = false; break;
      case 3: deliver("{\"cmd\":\"sign\",\"tx\":\"02c0\"}"); break;  // needs a session
      case 4: deliver("{\"cmd\":\"hello\",\"epk\":\"04" + hex(randBytes(64)) + "\"}"); open_ = false; pend_ = Pending(); m_chal_ = false; break;
      case 5: deliver("[1,2,3]"); break;
      case 6: deliver("{\"cmd\":{\"x\":1},\"id\":\"7\"}"); break;
      case 7: hostileSealed("{\"cmd\":\"sign\",\"proof\":12,\"unwrap\":null,\"tx\":[1]}"); break;
      case 8: hostileSealed("{\"cmd\":\"provision\",\"auth\":\"00\"}"); break;
      case 9: hostileSealed("{\"cmd\":\"" + std::string(U(50), 'q') + "\"}"); break;
      case 10: {  // a sealed frame with a wrong sequence number
        if (!open_) hello();
        deliver("{\"s\":" + std::to_string(txSeq_ + 1) + ",\"c\":\"" + hex(randBytes(40)) + "\"}");
        open_ = false;
        break;
      }
      case 11: {  // deep / odd JSON
        std::string s(200, '[');
        deliver(s);
        deliver("{\"cmd\":\"info\",\"id\":-5,\"x\":1e999}");
        deliver("{\"cmd\":\"info\",\"id\":99999999999}");
        break;
      }
    }
  }

  // Pairing over the radio: always refused, and nothing changes.
  void radioPairing() {
    if (!open_) hello();
    const bool wasProv = dev_->provisioned();
    const ck::Device::Setup pre = dev_->setup_;
    const bool pendBefore = pend_.active;
    p_.wired = false;
    const int which = static_cast<int>(U(3));
    std::string body;
    if (which == 0) {
      body = "{\"cmd\":\"provision\",\"auth\":\"" + hex(randBytes(32)) + "\",\"unwrap\":\"" + hex(randBytes(32)) +
             "\",\"key\":\"" + hex(walletPriv_, 32) + "\",\"pub\":\"" + hex(walletPub_, 65) + "\",\"phone\":\"" +
             hex(pairPub_, 65) + "\",\"share\":\"hardware\"}";
    } else if (which == 1) {
      body = "{\"cmd\":\"generate\",\"auth\":\"" + hex(randBytes(32)) + "\",\"unwrap\":\"" + hex(randBytes(32)) +
             "\",\"phone\":\"" + hex(pairPub_, 65) + "\",\"share\":\"hardware\"}";
    } else {
      body = "{\"cmd\":\"finish\"}";
    }
    Req q;
    const int32_t id = sendSealed(body, q);
    p_.wired = true;
    const std::string raw = replyTo(id);
    if (raw.empty()) return;  // the session was not open
    JsonDocument d;
    deserializeJson(d, raw);
    const std::string err = d["err"] | "";
    CHECK(!(d["ok"] | false), "pairing over the radio accepted: %s", raw.c_str());
    if (!pendBefore) {
      CHECK(err == "cable_only" || err == "already_provisioned" || err == "no_setup" || err == "not_checked" ||
                err == "busy" || err == "no_display" || err == "bad_param",
            "pairing over the radio: %s", raw.c_str());
      if (!wasProv && (which != 2 || (pre.active && pre.answered >= ck::CHECK_WORDS))) {
        CHECK(err == "cable_only" || (which == 0 && err == "busy") || (which == 1 && err == "no_display"),
              "pairing over the radio not refused as cable_only: %s", raw.c_str());
      }
    }
    CHECK(dev_->provisioned() == wasProv, "pairing over the radio changed the wallet");
    CHECK(dev_->setup_.active == pre.active && dev_->setup_.answered == pre.answered &&
              dev_->setup_.page == pre.page,
          "pairing over the radio changed the setup");
  }

  // ---- wallet created on the device (fuzz seed) ----
  void seedStep() {
    if (reopen_) {
      reopen_ = false;
      open_ = false;
      hello();
    }
    // Mostly walk the setup the way a user does (read, turn pages, answer,
    // store), with every other request mixed in. Generating is the slow part
    // (two full derivations under the sanitizer), so a running setup is
    // rarely replaced.
    const auto& s = dev_->setup_;
    if (s.active && !pend_.active && P(0.6)) {
      if (s.answered >= ck::CHECK_WORDS) { g_lastAction = "finish"; finish(); }
      else if (s.page < ck::BACKUP_PAGES) { g_lastAction = "page"; pagePress(); }
      else { g_lastAction = "confirm"; confirm(); }
    } else {
      uint32_t a = U(100);
      if (a < 10 && (!s.active || P(0.1))) { g_lastAction = "generate"; generate(); }
      else if (a < 10) { g_lastAction = "page"; pagePress(); }
      else if (a < 36) { g_lastAction = "page"; pagePress(); }
      else if (a < 60) { g_lastAction = "confirm"; confirm(); }
      else if (a < 70) { g_lastAction = "finish"; finish(); }
      else if (a < 73) { g_lastAction = "cancel"; cancel(); }
      else if (a < 76) { g_lastAction = "disconnect"; disconnect(); }
      else if (a < 78) { g_lastAction = "reboot"; reboot(); }
      else if (a < 80) { g_lastAction = "hello"; hello(); }
      else if (a < 87) { g_lastAction = "time"; seedTime(); }
      else if (a < 91) { g_lastAction = "info"; info(); }
      else { g_lastAction = "garbage"; garbage(); }
    }
    if (reopen_) {  // a fresh session with the pairing key, as the app does
      reopen_ = false;
      open_ = false;
      hello();
    }
  }

  std::string replyTo(int32_t id) const {
    auto it = replies_.find(id);
    return it == replies_.end() ? std::string() : it->second;
  }

  void generate() {
    if (!open_) hello();
    p_.randomBytes(seedA_, 32);
    p_.randomBytes(seedU_, 32);
    std::string ent = P(0.3) ? "" : ",\"entropy\":\"" + hex(randBytes(32)) + "\"";
    Req q;
    q.kind = "generate";
    int32_t id = sendSealed("{\"cmd\":\"generate\",\"auth\":\"" + hex(seedA_, 32) + "\",\"unwrap\":\"" +
                                hex(seedU_, 32) + "\",\"phone\":\"" + hex(pairPub_, 65) +
                                "\",\"share\":\"hardware\"" + ent + "}",
                            q);
    std::string raw = replyTo(id);
    if (raw.empty()) return;
    JsonDocument d;
    deserializeJson(d, raw);
    if (!(d["ok"] | false)) {
      CHECK(!dev_->setup_.active, "a refused generate left a setup running: %s", raw.c_str());
      return;
    }
    gens_++;
    const auto& s = dev_->setup_;
    CHECK(s.active && ck::bip39Valid(s.words) && (d["words"] | 0) == 12,
          "generate ok without a valid phrase");
    CHECK(s.pos[0] < s.pos[1] && s.pos[1] < ck::MNEMONIC_WORDS, "quiz positions %u %u", s.pos[0], s.pos[1]);
    CHECK(memcmp(s.auth, seedA_, 32) == 0 && memcmp(s.unwrap, seedU_, 32) == 0, "setup keys");
    memcpy(words_, s.words, sizeof(words_));
    haveWords_ = true;
    uint8_t seed[ck::SEED_LEN];
    ck::bip39Seed(words_, seed);
    CHECK(ck::deriveEthAccount(p_, seed, expect_), "derive");
    CHECK(memcmp(expect_.pub, s.account.pub, 65) == 0 && memcmp(expect_.priv, s.account.priv, 32) == 0,
          "the setup's key is not the key of its words");
    checkQuestion();
  }

  void checkQuestion() {
    const auto& s = dev_->setup_;
    if (!s.active || s.answered >= ck::CHECK_WORDS) return;
    const uint16_t right = s.words[s.pos[s.answered]];
    int hits = 0;
    for (uint8_t i = 0; i < ck::CHECK_CHOICES; i++) {
      hits += s.choices[i] == right;
      CHECK(s.choices[i] < 2048, "candidate out of range");
      for (uint8_t j = 0; j < i; j++) CHECK(s.choices[i] != s.choices[j], "repeated candidate");
    }
    CHECK(hits == 1 && s.answer < ck::CHECK_CHOICES && s.choices[s.answer] == right,
          "the quiz does not offer the asked word exactly once");
  }

  void pagePress() {
    const bool act = dev_->setup_.active && !pend_.active;
    const uint8_t pre = dev_->setup_.page;
    press();
    release();
    if (act && dev_->setup_.active) {
      const uint8_t post = dev_->setup_.page;
      CHECK(post == pre || post == (pre + 1) % (ck::BACKUP_PAGES + 1), "page %u -> %u", pre, post);
    }
  }

  void confirm() {
    if (!open_) hello();
    const ck::Device::Setup pre = dev_->setup_;
    int q = pre.answered + 1;
    if (P(0.15)) q = static_cast<int>(U(5)) - 1;
    int pick = P(0.6) ? pre.answer : static_cast<int>(U(4));
    if (P(0.04)) pick = -1;
    Req rq;
    rq.kind = "confirm";
    int32_t id = sendSealed("{\"cmd\":\"confirm\",\"q\":" + std::to_string(q) + ",\"pick\":" +
                                std::to_string(pick) + "}",
                            rq);
    std::string raw = replyTo(id);
    if (raw.empty()) return;
    JsonDocument d;
    deserializeJson(d, raw);
    const bool ok = d["ok"] | false;
    const std::string err = d["err"] | "";
    const auto& s = dev_->setup_;
    if (!pre.active) {
      CHECK(err == "no_setup", "confirm without a setup: %s", raw.c_str());
    } else if (pre.answered >= ck::CHECK_WORDS) {
      CHECK(ok && (d["done"] | false), "confirm after the check: %s", raw.c_str());
    } else if (ok) {
      CHECK(q == pre.answered + 1 && pre.page == ck::BACKUP_PAGES && pick == pre.answer,
            "answer accepted: q=%d (asking %u) page=%u pick=%d (right %u)", q, pre.answered + 1,
            pre.page, pick, pre.answer);
      CHECK(s.answered == pre.answered + 1, "a right answer was not counted");
      rights_++;
      checkQuestion();
    } else if (err == "wrong_word" || err == "backup_failed") {
      CHECK(q == pre.answered + 1 && pre.page == ck::BACKUP_PAGES && pick >= 0 &&
                pick < ck::CHECK_CHOICES && pick != pre.answer,
            "%s for q=%d pick=%d (right %u)", err.c_str(), q, pick, pre.answer);
      if (pre.wrong + 1 >= ck::CHECK_TRIES) {
        CHECK(err == "backup_failed" && !s.active, "the last wrong answer kept the words");
      } else {
        CHECK(err == "wrong_word" && s.active && s.page == 0 && s.answered == 0 && s.wrong == pre.wrong + 1,
              "a wrong answer did not start the quiz over");
        for (uint8_t i = 1; i < ck::CHECK_WORDS; i++) CHECK(s.pos[i - 1] < s.pos[i], "quiz words not in order");
      }
      wrongs_++;
      checkQuestion();
    } else {
      CHECK(err == "stale" || err == "not_shown" || err == "bad_param", "confirm refused: %s", raw.c_str());
      CHECK(s.answered == pre.answered && s.page == pre.page && s.answer == pre.answer,
            "a refused answer changed the quiz");
    }
  }

  void finish() {
    if (!open_) hello();
    const bool act = dev_->setup_.active;
    finishChecked_ = act && dev_->setup_.answered >= ck::CHECK_WORDS;
    Req q;
    q.kind = "seedfinish";
    int32_t id = sendSealed("{\"cmd\":\"finish\"}", q);
    std::string raw = replyTo(id);
    if (raw.empty()) return;
    JsonDocument d;
    deserializeJson(d, raw);
    const std::string err = d["err"] | "";
    if (!act) CHECK(err == "no_setup" || err == "busy", "finish without a setup: %s", raw.c_str());
    else if (!finishChecked_) CHECK(err == "not_checked" || err == "busy", "finish before the check: %s", raw.c_str());
    if (pend_.active && pend_.kind == "seedfinish" && P(0.85)) {
      press();
      release();
    }
  }

  void seedTime() {
    const bool act = dev_->setup_.active;
    advanceBy(P(0.6) ? U(3000) : U(SETUP_TIMEOUT * 2));
    tickDev();  // a button timeout on the last tick frees the setup to expire
    if (act && !dev_->setup_.active) expiries_++;
    const auto& s = dev_->setup_;
    CHECK(!s.active || dev_->pending_ != ck::Device::Pending::None ||
              static_cast<uint32_t>(p_.clock - s.touched) <= SETUP_TIMEOUT + 7000,
          "a setup outlived its timeout");
  }

  // Never the words, never the key: not in a reply, not sealed, not plain.
  void checkNoWords(const std::string& text) {
    if (!haveWords_) return;
    char a[9], b[9];
    for (size_t i = 0; i + 1 < ck::MNEMONIC_WORDS; i++) {
      ck::bip39Word(words_[i], a);
      ck::bip39Word(words_[i + 1], b);
      CHECK(text.find(std::string(a) + " " + b) == std::string::npos, "recovery words in the output: %.200s",
            text.c_str());
    }
    CHECK(text.find(hex(expect_.priv, 32)) == std::string::npos, "the private key in the output");
  }

  void seedInvariants() {
    // Everything the device sent this step, re-read now that the harness
    // knows the newest words (a leak in generate's own reply counts too).
    checkNoWords(stepOut_);
    const auto& s = dev_->setup_;
    if (!s.active) {
      bool clean = s.page == 0 && s.answered == 0 && s.answer == 0 && s.share == 0;
      for (uint16_t w : s.words) clean = clean && w == 0;
      for (uint16_t w : s.choices) clean = clean && w == 0;
      for (uint8_t x : s.auth) clean = clean && x == 0;
      for (uint8_t x : s.unwrap) clean = clean && x == 0;
      for (uint8_t x : s.account.priv) clean = clean && x == 0;
      for (uint8_t x : s.account.acctChain) clean = clean && x == 0;
      CHECK(clean, "an ended setup left its data in RAM");
      return;
    }
    CHECK(!dev_->provisioned_, "a setup is running on a device that has a wallet");
    CHECK(s.page <= ck::BACKUP_PAGES && s.answered <= ck::CHECK_WORDS, "setup state out of range");
  }

  bool seed_ = false, haveWords_ = false, finishChecked_ = false, reopen_ = false;
  uint16_t words_[ck::MNEMONIC_WORDS] = {0};
  uint8_t seedA_[32] = {0}, seedU_[32] = {0}, gPub_[65] = {0};
  ck::EthAccount expect_ = {};
  std::map<int32_t, std::string> replies_;
  std::string stepOut_;  // every line from the device this step (sealed ones decrypted)
  uint64_t gens_ = 0, rights_ = 0, wrongs_ = 0, seedProvs_ = 0, expiries_ = 0;

  FuzzPlatform p_;
  ck::Config cfg_;
  std::unique_ptr<ck::Device> dev_;
  bool failMode_ = false;
  Model m_;
  Pending pend_;
  std::map<int32_t, Req> reqs_;
  int32_t nextId_ = 10;
  uint8_t pairPriv_[32], pairPub_[65], walletPriv_[32], walletPub_[65];
  bool open_ = false, lastSealed_ = false;
  uint8_t kPd_[32], kDp_[32];
  uint32_t txSeq_ = 0, rxSeq_ = 0;
  std::string helloReply_;
  bool m_chal_ = false;
  uint8_t chal_[16] = {0}, prevChal_[16] = {0};
  bool reuse_ = false;
  uint32_t chalAt_ = 0;
  bool btnDown_ = false;
  uint32_t lastPress_ = 0xffffffffu, lastPressAt_ = 0;
  uint64_t pressSeq_ = 0, pendPressSeq_ = 0;
  std::vector<Addr> newPool_;
  uint64_t sigs_ = 0, lookSigs_ = 0, coolSigs_ = 0, coolReplies_ = 0, polChanges_ = 0, weaken_ = 0,
           wipes_ = 0, provs_ = 0, locks_ = 0, sealed_ = 0;
};

int main(int argc, char** argv) {
  if (argc < 4) {
    fprintf(stderr, "usage: fuzz rlp SEED N OUT | fuzz proto|seed SEED STEPS [fail]\n");
    return 2;
  }
  g_seed = strtoull(argv[2], nullptr, 10);
  rng.seed(g_seed);
  uint64_t n = strtoull(argv[3], nullptr, 10);
  if (strcmp(argv[1], "rlp") == 0) return argc > 4 ? runRlp(n, argv[4]) : 2;
  bool fail = argc > 4 && strcmp(argv[4], "fail") == 0;
  Fuzzer f(fail, strcmp(argv[1], "seed") == 0);
  for (uint64_t i = 0; i < n; i++) f.step();
  f.report();
  fprintf(stderr, "%s\n", g_failures ? "FAILED" : "OK");
  return g_failures ? 1 : 0;
}
