<?php
/**
 * End-to-end check of the live endpoint, run on the server as www:
 *
 *   sudo -u www php /www/private/simonlabbe.fr/g1-feedback/test.php
 *
 * Covers the proof of work (good, wrong nonce, raised difficulty, expired,
 * replayed), validation (control and bidi characters included), both size
 * limits (the script's 8 KiB, Apache's 16 KiB on chunked bodies), the honeypot, the hourly
 * limit and the daily limits per address and per network.
 * It reads config.php next to it to forge an expired challenge and to reset
 * its own rate-limit buckets, and removes every message it stored at the end.
 * The one valid message is mailed like any other: expect one mail titled
 * "[G1 feedback] Opinion - [endpoint test] please ignore". With --no-mail,
 * today's mail counter is set to the cap for the run, then put back, so the
 * message is stored without a mail.
 */
declare(strict_types=1);

if (PHP_SAPI !== 'cli') exit(1);

const URL = 'https://simonlabbe.fr/g1/feedback';
const DIR = __DIR__;
$cfg = require DIR . '/config.php';

// The endpoint's own limits and bucket names, without handling a request.
define('G1FB_LIBRARY', true);
require '/www/wwwroot/simonlabbe.fr/g1/feedback.php';

function http(string $method, string $url, ?string $body = null, string $type = 'application/json',
    bool $chunked = false): array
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
        curl_setopt($ch, CURLOPT_HTTPHEADER, ["Content-Type: $type"]
            + ($chunked ? [1 => 'Transfer-Encoding: chunked'] : []));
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
/** This machine's bucket file: calling its own name, it comes from its public IP. */
function bucket(string $scope, bool $network = false): string
{
    return DIR . "/rate/$scope-" . g1fb_bucket(gethostbyname('simonlabbe.fr'), $network) . '.json';
}

function reset_rate(array $cfg): void
{
    foreach (['post', 'challenge', 'day'] as $scope) @unlink(bucket($scope));
    @unlink(bucket('net', true));
}

/** Fills a daily bucket as if $n messages had just been stored. */
function fill_day(string $file, int $n): void
{
    file_put_contents($file, json_encode(array_fill(0, $n, time())));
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

// --no-mail: today's counter at the cap while the test runs.
$mailed = DIR . '/count/mailed-' . date('Y-m-d') . '.json';
$mailedBefore = is_file($mailed) ? file_get_contents($mailed) : null;
if (in_array('--no-mail', $argv, true)) {
    $now = (int) (json_decode((string) $mailedBefore, true)['n'] ?? 0);
    @mkdir(DIR . '/count', 0750);
    file_put_contents($mailed, json_encode(['n' => max($now, G1FB_DAY_MAIL)]));
}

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
[$code] = http('POST', URL, json_encode(solved(message(['email' => "\"\x1b]0;x\x07\"@example.com"]))));
check('ESC and BEL in the e-mail', 400, $code);
reset_rate($cfg);
[$code] = http('POST', URL, json_encode(solved(message(['message' => "[endpoint test] \u{202E}gpj.exe"]))));
check('RLO in the message', 400, $code);
[$code] = http('POST', URL, json_encode(solved(message(['message' => "[endpoint test]\rover"]))));
check('lone CR in the message', 400, $code);
[$code] = http('POST', URL, json_encode(solved(message(['tech' => ['app' => "1\x1b[8m"]]))));
check('ESC in tech', 400, $code);
reset_rate($cfg);

// 9. Too big, declared up front.
[$code] = http('POST', URL, json_encode(message(['message' => str_repeat('x', 9000)])));
check('body over 8 KiB', 413, $code);
[$code] = http('POST', URL, json_encode(message(['message' => str_repeat('x', 9000)])), 'application/json', true);
check('chunked body over 8 KiB', 413, $code);
// Chunked past 16 KiB: Apache's LimitRequestBody stops the spooling and
// PHP gets an empty body.
[$code] = http('POST', URL, json_encode(message(['message' => str_repeat('x', 17000)])), 'application/json', true);
check('chunked body over 16 KiB, cut by Apache', 400, $code);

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

// 12. Daily limits: a full bucket for this address, then for its /24.
//     Refused (429), nothing stored, and the id freed for a later retry.
reset_rate($cfg);
foreach ([['day', false, G1FB_PER_IP_DAY, 'address'], ['net', true, G1FB_PER_NET_DAY, '/24']] as [$scope, $net, $n, $what]) {
    fill_day(bucket($scope, $net), $n);
    $m = solved(message());
    $ids[] = $m['id'];
    [$code] = http('POST', URL, json_encode($m));
    check("daily limit of the $what full", 429, $code);
    check("  id freed for a retry", 0, (int) is_file(DIR . '/ids/' . $m['id']));
    reset_rate($cfg);
}

// 13. Rate limit: the sixth post within the hour is refused.
for ($i = 1; $i <= 5; $i++) http('POST', URL, '{}');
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
if (in_array('--no-mail', $argv, true)) {
    $mailedBefore === null ? @unlink($mailed) : file_put_contents($mailed, $mailedBefore);
}

echo $fail ? "\n$fail FAILED\n" : "\nall passed\n";
exit($fail ? 1 : 0);
