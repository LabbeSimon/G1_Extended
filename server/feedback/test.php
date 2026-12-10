<?php
/**
 * End-to-end check of the live endpoint, run on the server as www:
 *
 *   sudo -u www php /www/private/simonlabbe.fr/g1-feedback/test.php
 *
 * Covers the proof of work (good, wrong nonce, raised difficulty, expired,
 * replayed), validation, the size limit, the honeypot and the rate limit.
 * It reads config.php next to it to forge an expired challenge and to reset
 * its own rate-limit buckets, and removes every message it stored at the end.
 * The one valid message is mailed like any other: expect one mail titled
 * "[G1 feedback] Opinion - [endpoint test] please ignore".
 */
declare(strict_types=1);

if (PHP_SAPI !== 'cli') exit(1);

const URL = 'https://simonlabbe.fr/g1/feedback';
const DIR = __DIR__;
$cfg = require DIR . '/config.php';

function http(string $method, string $url, ?string $body = null, string $type = 'application/json'): array
{
    $ch = curl_init($url);
    curl_setopt_array($ch, [
        CURLOPT_RETURNTRANSFER => true,
        CURLOPT_TIMEOUT        => 20,
        CURLOPT_IPRESOLVE      => CURL_IPRESOLVE_V4,
        CURLOPT_CUSTOMREQUEST  => $method,
        CURLOPT_USERAGENT      => 'G1Extended-feedback-test',
    ]);
    if ($body !== null) {
        curl_setopt($ch, CURLOPT_POSTFIELDS, $body);
        curl_setopt($ch, CURLOPT_HTTPHEADER, ["Content-Type: $type"]);
    }
    $out = (string) curl_exec($ch);
    $code = (int) curl_getinfo($ch, CURLINFO_HTTP_CODE);
    curl_close($ch);
    return [$code, $out];
}

function zero_bits(string $d): int
{
    $n = 0;
    foreach (str_split($d) as $c) {
        $b = ord($c);
        if ($b === 0) { $n += 8; continue; }
        while (($b & 0x80) === 0) { $n++; $b <<= 1; }
        break;
    }
    return $n;
}

function solve(string $challenge, int $bits): int
{
    for ($n = 0; ; $n++) {
        if (zero_bits(hash('sha256', $challenge . $n, true)) >= $bits) return $n;
    }
}

function challenge(): array
{
    [$code, $out] = http('GET', URL . '/challenge');
    $c = json_decode($out, true);
    if ($code !== 200 || !is_array($c)) throw new RuntimeException("challenge: HTTP $code $out");
    return $c;
}

function uuid(): string
{
    $b = random_bytes(16);
    $b[6] = chr((ord($b[6]) & 0x0f) | 0x40);
    $b[8] = chr((ord($b[8]) & 0x3f) | 0x80);
    return vsprintf('%s%s-%s-%s-%s-%s%s%s', str_split(bin2hex($b), 4));
}

function message(array $over = []): array
{
    return $over + [
        'schema'    => 1,
        'id'        => uuid(),
        'type'      => 'opinion',
        'message'   => '[endpoint test] please ignore',
        'rating'    => 5,
        'createdAt' => gmdate('c'),
    ];
}

function solved(array $msg): array
{
    $c = challenge();
    return $msg + ['challenge' => $c['challenge'], 'nonce' => solve($c['challenge'], $c['difficulty'])];
}

/**
 * Forget this machine's requests, so each block starts with a full quota.
 * Calling its own public name, the server arrives from its own public IP.
 */
function reset_rate(array $cfg): void
{
    $bucket = hash('sha256', ($cfg['ip_salt'] ?? 'g1fb') . '|' . inet_pton(gethostbyname('simonlabbe.fr')));
    @unlink(DIR . "/rate/post-$bucket.json");
    @unlink(DIR . "/rate/challenge-$bucket.json");
}

$fail = 0;
$ids = [];
function check(string $what, int $want, int $got): void
{
    global $fail;
    printf("%-46s want %d got %d  %s\n", $what, $want, $got, $want === $got ? 'ok' : 'FAIL');
    if ($want !== $got) $fail++;
}

reset_rate($cfg);

// 1. Challenge shape.
$c = challenge();
check('GET challenge', 1, (int) (preg_match('/^1\.[0-9a-f]{32}\.\d{10}\.\d+\.[0-9a-f]{64}$/', $c['challenge'])
    && $c['difficulty'] >= 8 && $c['expires'] > time()));

// 2. A good message.
$good = solved(message());
$ids[] = $good['id'];
[$code] = http('POST', URL, json_encode($good));
check('valid message', 200, $code);

// 3. The same solved challenge again, as another message.
$replay = $good;
$replay['id'] = uuid();
[$code] = http('POST', URL, json_encode($replay));
check('replayed challenge', 403, $code);

// 4. A nonce that does not do the work.
$c = challenge();
$n = 0;
while (zero_bits(hash('sha256', $c['challenge'] . $n, true)) >= $c['difficulty']) $n++;
[$code] = http('POST', URL, json_encode(message() + ['challenge' => $c['challenge'], 'nonce' => $n]));
check('wrong nonce', 403, $code);

// 5. Lowering the signed difficulty breaks the signature.
reset_rate($cfg);
$c = challenge();
$cheap = preg_replace('/\.(\d+)\.([0-9a-f]{64})$/', '.1.$2', $c['challenge']);
[$code] = http('POST', URL, json_encode(message() + ['challenge' => $cheap, 'nonce' => solve($cheap, 1)]));
check('difficulty lowered', 403, $code);

// 6. Expired, though correctly signed and solved.
$body = '1.' . bin2hex(random_bytes(16)) . '.' . (time() - 10) . '.8';
$old = $body . '.' . hash_hmac('sha256', $body, $cfg['pow_key']);
[$code] = http('POST', URL, json_encode(message() + ['challenge' => $old, 'nonce' => solve($old, 8)]));
check('expired challenge', 403, $code);

// 7. Missing proof of work.
[$code] = http('POST', URL, json_encode(message()));
check('no proof of work', 403, $code);

// 8. Valid work, invalid message.
reset_rate($cfg);
[$code] = http('POST', URL, json_encode(solved(message(['message' => '   ']))));
check('empty message', 400, $code);
[$code] = http('POST', URL, json_encode(solved(message(['email' => 'not an address']))));
check('bad e-mail', 400, $code);

// 9. Too big, declared up front.
[$code] = http('POST', URL, json_encode(message(['message' => str_repeat('x', 9000)])));
check('body over 8 KiB', 413, $code);

// 10. Honeypot: success on the surface, nothing stored.
$trap = solved(message(['website' => 'http://spam.example']));
[$code] = http('POST', URL, json_encode($trap));
check('honeypot', 200, $code);

// 11. Wrong method and content type.
[$code] = http('GET', URL);
check('GET on the message route', 405, $code);
reset_rate($cfg);
[$code] = http('POST', URL, 'message=hi', 'application/x-www-form-urlencoded');
check('form-encoded body', 415, $code);

// 12. Rate limit: the sixth post within the hour is refused.
for ($i = 2; $i <= 5; $i++) http('POST', URL, '{}');
[$code] = http('POST', URL, '{}');
check('6th post in an hour', 429, $code);

// Clean up: the stored test lines, their ids, this machine's bucket.
$stored = 0;
foreach (glob(DIR . '/feedback-*.jsonl') ?: [] as $f) {
    $lines = file($f, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) ?: [];
    $keep = array_filter($lines, static function ($l) use ($ids, $trap, &$stored) {
        $e = json_decode($l, true);
        if (($e['id'] ?? '') === $trap['id']) { global $fail; $fail++; echo "honeypot message was STORED\n"; }
        $mine = in_array($e['id'] ?? '', $ids, true);
        if ($mine) $stored++;
        return !$mine;
    });
    $keep ? file_put_contents($f, implode("\n", $keep) . "\n", LOCK_EX) : unlink($f);
}
check('valid message stored once, then removed', 1, $stored);
foreach ($ids as $id) @unlink(DIR . "/ids/$id");
reset_rate($cfg);

echo $fail ? "\n$fail FAILED\n" : "\nall passed\n";
exit($fail ? 1 : 0);
