<?php
/**
 * G1 Extended — in-app feedback endpoint.
 *
 *   GET  https://simonlabbe.fr/g1/feedback/challenge   a proof-of-work puzzle
 *   POST https://simonlabbe.fr/g1/feedback             the message
 *   Content-Type: application/json, body <= 8 KiB
 *
 * Installed on simonlabbe.fr (aaPanel, Apache + PHP-FPM 8.3):
 *   /www/wwwroot/simonlabbe.fr/g1/feedback.php     this file
 *   /www/wwwroot/simonlabbe.fr/g1/.htaccess        maps /g1/feedback here
 *   /www/private/simonlabbe.fr/g1-feedback/        data, outside the web root
 *       config.php            SMTP account and IP salt (config.example.php)
 *       feedback-YYYY-MM.jsonl one JSON line per message, kept 12 months
 *       rate/ ids/ count/ pow/ rate limiting, de-duplication and spent
 *                             puzzles, all short-lived
 *       mail.log              mail failures only
 *   read.php (same folder)    prints the messages: sudo -u www php read.php
 *   /etc/cron.d/g1-feedback    runs "php feedback.php daily" once a day as www
 *                             (file "cron" here): retention and housekeeping,
 *                             whether or not messages keep arriving
 *
 * Ownership: every PHP script of simonlabbe.fr runs as www in the same pool,
 * so www gets no more than it needs.
 *   g1/ and its files          root:root, 755 and 644: read, never rewritten
 *   g1-feedback/               root:www 1770: www creates its own files, and
 *                             the sticky bit stops it from deleting or
 *                             replacing root's (config.php, read.php, test.php)
 *   config.php                 root:www 640: www must read it to send mail
 * Anything else that runs as www can still read config.php; only a pool of
 * its own for /g1/ (own user, open_basedir on g1/ and g1-feedback/) would
 * close that.
 *
 * What a message is: {schema: 1, id: uuid, type: feature|opinion|bug,
 * message: 1..2000 chars, rating?: 1..5, email?: string, tech?: {app,
 * android, firmware}, createdAt?: ISO 8601, challenge: string, nonce: int}.
 * Unknown keys are dropped, and so are challenge and nonce once checked.
 *
 * Proof of work: before each send the phone asks for a challenge and spends
 * about a second finding a nonce such that SHA-256(challenge . nonce) starts
 * with `difficulty` zero bits. The challenge is 16 random bytes, an expiry
 * and the difficulty, signed with an HMAC whose key never leaves this server:
 * nothing is stored to issue one, and nothing in it or in the nonce relates
 * to the device or the person. It is disposable work, there to make sending
 * in bulk cost something. A spent challenge is remembered until it expires.
 *
 * The app is public, so there is no secret to check: abuse is held off by
 * per-IP and per-network limits, a honeypot field, a size limit, and answers
 * that never say more than {"ok":true|false}. There is no cap for everyone
 * together: a handful of addresses must not be able to close the form for
 * all. The IP is never stored with the message: only a salted hash of it
 * (and of its /24, or /48 in IPv6), in the rate-limit folder, for a day.
 *
 * Mail: one per message for the first G1FB_DAY_MAIL of the day; past that,
 * the messages are only stored, and the daily job sends one summary of them
 * the next morning (counts only, nothing a sender wrote).
 *
 * Mail goes through the SMTP account already used by project.simonlabbe.fr
 * (group.rayor.fr): the local sendmail daemon is not running on this server.
 * The user's address is only ever a Reply-To, never the From.
 */
declare(strict_types=1);

const G1FB_DIR          = '/www/private/simonlabbe.fr/g1-feedback';
const G1FB_MAX_BODY     = 8192;  // bytes
const G1FB_MAX_MESSAGE  = 2000;  // characters
const G1FB_PER_IP       = 5;     // posts per IP (or IPv6 /64)...
const G1FB_WINDOW       = 3600;  // ...per hour
const G1FB_DAY          = 86400;
const G1FB_PER_IP_DAY   = 10;    // messages stored per IP (or IPv6 /64) per 24 h
const G1FB_PER_NET_DAY  = 30;    // messages stored per IPv4 /24 (or IPv6 /48) per 24 h
const G1FB_MIN_FREE     = 1 << 30;  // below 1 GiB free on the disk, store nothing (503)
const G1FB_CHALLENGES   = 30;    // challenges per IP per hour
const G1FB_POW_TTL      = 300;   // seconds a challenge stays valid
const G1FB_POW_BITS     = 17;    // default difficulty, ~1 s on a mid-range phone
const G1FB_DAY_MAIL     = 10;    // mails per day; past it, stored, then one summary
const G1FB_KEEP_MONTHS  = 12;    // a message is deleted at most this many months after it came
const G1FB_TYPES        = ['feature' => 'Feature request', 'opinion' => 'Opinion', 'bug' => 'Bug'];
const G1FB_TECH_KEYS    = ['app', 'android', 'firmware'];

// Refused anywhere in a message: C0 controls but tab and line feed (so a lone
// CR too), DEL, C1, the bidi marks and overrides (U+061C, U+200E/F,
// U+202A-E, U+2066-9) and the Unicode line and paragraph separators. They
// could drive a terminal (ESC, OSC 52 clipboard writes) or disguise a mail
// subject ("gpj.exe" shown as "exe.jpg"). Zero-width joiners stay: emoji
// sequences and several scripts need them.
const G1FB_BAD_CHARS    = '\x00-\x08\x0B-\x1F\x7F\x{80}-\x{9F}\x{061C}\x{200E}\x{200F}'
                        . '\x{202A}-\x{202E}\x{2066}-\x{2069}\x{2028}\x{2029}';

date_default_timezone_set('Europe/Paris');

/** Sends the generic answer and stops. Nothing about the request is echoed. */
function g1fb_reply(int $code, bool $finish = true): void
{
    http_response_code($code);
    header('Content-Type: application/json');
    header('Cache-Control: no-store');
    header('X-Content-Type-Options: nosniff');
    if ($code === 405) header('Allow: POST');
    echo $code < 300 ? '{"ok":true}' : '{"ok":false}';
    if ($finish) exit;
}

function g1fb_config(): array
{
    static $cfg = null;
    if ($cfg === null) {
        $f = G1FB_DIR . '/config.php';
        $cfg = is_file($f) ? (array) require $f : [];
    }
    return $cfg;
}

function g1fb_log(string $file, string $line): void
{
    @file_put_contents(G1FB_DIR . '/' . $file, '[' . date('c') . "] $line\n", FILE_APPEND | LOCK_EX);
}

/**
 * One bucket per IPv4 address, one per IPv6 /64 (what one customer gets).
 * With $network: one per IPv4 /24, one per IPv6 /48.
 */
function g1fb_bucket(string $ip, bool $network = false): string
{
    $packed = @inet_pton($ip);
    if ($packed !== false) {
        $v6 = strlen($packed) === 16;
        $packed = substr($packed, 0, $network ? ($v6 ? 6 : 3) : ($v6 ? 8 : 4));
    }
    $salt = (string) (g1fb_config()['ip_salt'] ?? 'g1fb');
    return hash('sha256', $salt . '|' . ($packed === false ? $ip : $packed));
}

/** Read-modify-write a small JSON file under an exclusive lock. */
function g1fb_locked(string $path, callable $update)
{
    $fh = @fopen($path, 'c+');
    if (!$fh) return null;
    try {
        flock($fh, LOCK_EX);
        $data = json_decode((string) stream_get_contents($fh), true);
        [$data, $result] = $update(is_array($data) ? $data : []);
        ftruncate($fh, 0);
        rewind($fh);
        fwrite($fh, json_encode($data));
        fflush($fh);
        return $result;
    } finally {
        flock($fh, LOCK_UN);
        fclose($fh);
    }
}

/**
 * True when this IP (or its network, $network) may make another request in
 * the sliding $window; records the attempt only then.
 */
function g1fb_rate_ok(string $ip, string $scope = 'post', int $limit = G1FB_PER_IP,
    int $window = G1FB_WINDOW, bool $network = false): bool
{
    $dir = G1FB_DIR . '/rate';
    if (!is_dir($dir)) @mkdir($dir, 0750, true);
    $now = time();

    // Housekeeping now and then: a bucket untouched for a day is empty.
    if (random_int(1, 20) === 1) g1fb_sweep($dir, G1FB_DAY);

    $file = $dir . '/' . $scope . '-' . g1fb_bucket($ip, $network) . '.json';
    $ok = g1fb_locked($file, static function (array $hits) use ($now, $limit, $window) {
        $hits = array_values(array_filter($hits, static fn ($t) => is_int($t) && $now - $t < $window));
        if (count($hits) >= $limit) return [$hits, false];
        $hits[] = $now;
        return [$hits, true];
    });
    return $ok !== false;   // a storage hiccup lets the request through
}

/** Increments today's counter named $name; returns the new value. */
function g1fb_count(string $name): int
{
    $dir = G1FB_DIR . '/count';
    if (!is_dir($dir)) @mkdir($dir, 0750, true);
    $day = date('Y-m-d');
    if (random_int(1, 20) === 1) g1fb_sweep($dir, 3 * G1FB_DAY);
    $n = g1fb_locked("$dir/$name-$day.json", static function (array $c) {
        $n = (int) ($c['n'] ?? 0) + 1;
        return [['n' => $n], $n];
    });
    return (int) $n;
}

/** True when $s holds a refused character ($line: tab and line feed too). */
function g1fb_has_bad_chars(string $s, bool $line = false): bool
{
    return preg_match('/[' . G1FB_BAD_CHARS . ($line ? '\t\n' : '') . ']/u', $s) !== 0;
}

/** One line, for a mail subject: every control and format character goes. */
function g1fb_clean_line(string $s, int $max): string
{
    $s = preg_replace('/(?:(?![\x{200C}\x{200D}])[\p{Cc}\p{Cf}\p{Zl}\p{Zp}])+/u', ' ', $s) ?? '';
    return mb_substr(trim($s), 0, $max);
}

/** The validated message, or null. Only known fields survive. */
function g1fb_validate(array $in): ?array
{
    if (($in['schema'] ?? null) !== 1) return null;

    $id = $in['id'] ?? null;
    if (!is_string($id) || !preg_match('/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/', $id)) return null;

    $type = $in['type'] ?? null;
    if (!is_string($type) || !isset(G1FB_TYPES[$type])) return null;

    $message = $in['message'] ?? null;
    if (!is_string($message)) return null;
    // Line breaks and tabs only: any other control or bidi character is refused.
    $message = str_replace("\r\n", "\n", $message);
    if (g1fb_has_bad_chars($message)) return null;
    $message = trim($message);
    $length = mb_strlen($message);
    if ($length < 1 || $length > G1FB_MAX_MESSAGE) return null;

    $rating = $in['rating'] ?? null;
    if ($rating !== null && (!is_int($rating) || $rating < 1 || $rating > 5)) return null;

    $email = $in['email'] ?? null;
    if ($email === '') $email = null;
    if ($email !== null) {
        // Printable ASCII only: FILTER_VALIDATE_EMAIL lets ESC, BEL or VT
        // through inside a quoted local part.
        if (!is_string($email) || strlen($email) > 254 || preg_match('/[^\x21-\x7E]/', $email)
            || filter_var($email, FILTER_VALIDATE_EMAIL) === false) return null;
    }

    $tech = $in['tech'] ?? null;
    if ($tech !== null) {
        if (!is_array($tech) || array_is_list($tech) && $tech !== []) return null;
        $clean = [];
        foreach (G1FB_TECH_KEYS as $k) {
            if (!isset($tech[$k])) continue;
            if (!is_string($tech[$k]) || g1fb_has_bad_chars($tech[$k], true)) return null;
            $v = g1fb_clean_line($tech[$k], 64);
            if ($v !== '') $clean[$k] = $v;
        }
        $tech = $clean ?: null;
    }

    $created = $in['createdAt'] ?? null;
    if (is_string($created) && g1fb_has_bad_chars($created, true)) return null;
    $created = is_string($created) ? g1fb_clean_line($created, 40) : null;

    return [
        'received'  => date('c'),
        'id'        => $id,
        'type'      => $type,
        'rating'    => $rating,
        'email'     => $email,
        'tech'      => $tech,
        'createdAt' => $created,
        'message'   => $message,
    ];
}

/** True the first time an id is seen: the app retries, the server stores once. */
function g1fb_first_time(string $id): bool
{
    $dir = G1FB_DIR . '/ids';
    if (!is_dir($dir)) @mkdir($dir, 0750, true);
    if (random_int(1, 50) === 1) {
        foreach (glob($dir . '/*') ?: [] as $f) {
            if (time() - (int) @filemtime($f) > 30 * 86400) @unlink($f);
        }
    }
    $fh = @fopen("$dir/$id", 'x');
    if ($fh === false) return !is_file("$dir/$id");
    fclose($fh);
    return true;
}

/** Deletes the files in $dir whose mtime is more than $age seconds old. */
function g1fb_sweep(string $dir, int $age): void
{
    $now = time();
    foreach (glob($dir . '/*') ?: [] as $f) {
        if (is_file($f) && $now - (int) @filemtime($f) > $age) @unlink($f);
    }
}

/**
 * Retention, in whole months: on the 1st of December 2026 the file of
 * December 2025 goes, so nothing is kept longer than G1FB_KEEP_MONTHS.
 */
function g1fb_purge(): void
{
    $oldest = date('Y-m', strtotime('first day of -' . (G1FB_KEEP_MONTHS - 1) . ' months'));
    foreach (glob(G1FB_DIR . '/feedback-*.jsonl') ?: [] as $f) {
        if (preg_match('/feedback-(\d{4}-\d{2})\.jsonl$/', $f, $m) && $m[1] < $oldest) @unlink($f);
    }
}

function g1fb_store(array $entry): bool
{
    g1fb_purge();

    $file = G1FB_DIR . '/feedback-' . date('Y-m') . '.jsonl';
    $line = json_encode($entry, JSON_UNESCAPED_UNICODE | JSON_UNESCAPED_SLASHES) . "\n";
    $ok = @file_put_contents($file, $line, FILE_APPEND | LOCK_EX) !== false;
    @chmod($file, 0640);
    return $ok;
}

/* ---------------------------------------------------------- proof of work */

function g1fb_pow_key(): string
{
    $key = (string) (g1fb_config()['pow_key'] ?? '');
    if (strlen($key) < 32) throw new RuntimeException('pow_key missing from config.php');
    return $key;
}

function g1fb_pow_bits(): int
{
    $bits = (int) (g1fb_config()['pow_difficulty'] ?? G1FB_POW_BITS);
    return max(8, min(24, $bits));
}

/** "1.<32 hex random>.<expires>.<difficulty>.<64 hex HMAC>" — no state kept. */
function g1fb_pow_issue(): array
{
    $expires = time() + G1FB_POW_TTL;
    $bits = g1fb_pow_bits();
    $body = '1.' . bin2hex(random_bytes(16)) . ".$expires.$bits";
    return [
        'challenge'  => $body . '.' . hash_hmac('sha256', $body, g1fb_pow_key()),
        'difficulty' => $bits,
        'expires'    => $expires,
    ];
}

function g1fb_zero_bits(string $digest): int
{
    $n = 0;
    foreach (str_split($digest) as $c) {
        $b = ord($c);
        if ($b === 0) { $n += 8; continue; }
        while (($b & 0x80) === 0) { $n++; $b <<= 1; }
        break;
    }
    return $n;
}

/**
 * Checks the solved puzzle and spends it. Returns '' when good, otherwise a
 * short reason for the log (the client only ever sees a 403).
 */
function g1fb_pow_check(mixed $challenge, mixed $nonce): string
{
    if (!is_string($challenge) || !is_int($nonce) || $nonce < 0) return 'missing';
    if (!preg_match('/^1\.([0-9a-f]{32})\.(\d{10})\.(\d{1,2})\.([0-9a-f]{64})$/', $challenge, $m)) return 'malformed';

    $body = "1.{$m[1]}.{$m[2]}.{$m[3]}";
    if (!hash_equals(hash_hmac('sha256', $body, g1fb_pow_key()), $m[4])) return 'signature';

    $expires = (int) $m[2];
    if ($expires < time() || $expires > time() + G1FB_POW_TTL + 60) return 'expired';

    // The difficulty is signed, so it cannot have been lowered on the way.
    if (g1fb_zero_bits(hash('sha256', $challenge . $nonce, true)) < (int) $m[3]) return 'work';

    // Spent: remembered until the challenge would have expired anyway.
    $dir = G1FB_DIR . '/pow';
    if (!is_dir($dir)) @mkdir($dir, 0750, true);
    if (random_int(1, 20) === 1) {
        foreach (glob($dir . '/*') ?: [] as $f) {
            if ((int) @filemtime($f) < time()) @unlink($f);
        }
    }
    $spent = $dir . '/' . hash('sha256', $challenge);
    $fh = @fopen($spent, 'x');
    if ($fh === false) return 'replayed';
    fclose($fh);
    @touch($spent, $expires);
    return '';
}

/* ---------------------------------------------------------------- mail */

function g1fb_smtp_cmd($fh, string $cmd, array $expect): void
{
    if ($cmd !== '') fwrite($fh, $cmd . "\r\n");
    $resp = '';
    while (($line = fgets($fh, 1024)) !== false) {
        $resp .= $line;
        if (strlen($line) < 4 || $line[3] !== '-') break;
    }
    if (!in_array((int) substr($resp, 0, 3), $expect, true)) {
        throw new RuntimeException(($cmd === '' ? '(greeting)' : strtok($cmd, ' ')) . ' -> ' . trim($resp));
    }
}

/** Same minimal SMTP client as project.simonlabbe.fr/todo/mailer.php. */
function g1fb_mail(array $cfg, string $subject, string $text, ?string $replyTo): string
{
    $host = (string) ($cfg['smtp_host'] ?? '');
    $user = (string) ($cfg['smtp_user'] ?? '');
    $pass = (string) ($cfg['smtp_pass'] ?? '');
    $to   = (string) ($cfg['mail_to'] ?? '');
    if ($host === '' || $user === '' || $pass === '' || $to === '') return 'SMTP not configured';

    $port     = (int) ($cfg['smtp_port'] ?? 465);
    $secure   = (string) ($cfg['smtp_secure'] ?? 'ssl');
    $verify   = (bool) ($cfg['smtp_verify'] ?? true);
    $from     = (string) ($cfg['mail_from'] ?? $user);
    $fromName = (string) ($cfg['mail_from_name'] ?? 'G1 Extended');

    $fh = null;
    try {
        $ctx = stream_context_create(['ssl' => ['verify_peer' => $verify, 'verify_peer_name' => $verify]]);
        $fh = @stream_socket_client(($secure === 'ssl' ? 'ssl://' : 'tcp://') . "$host:$port",
            $errno, $errstr, 10, STREAM_CLIENT_CONNECT, $ctx);
        if (!$fh) throw new RuntimeException("connect $host:$port - " . ($errstr ?: 'TLS refused'));
        stream_set_timeout($fh, 15);

        g1fb_smtp_cmd($fh, '', [220]);
        g1fb_smtp_cmd($fh, 'EHLO simonlabbe.fr', [250]);
        if ($secure === 'starttls') {
            g1fb_smtp_cmd($fh, 'STARTTLS', [220]);
            if (!stream_socket_enable_crypto($fh, true, STREAM_CRYPTO_METHOD_TLS_CLIENT)) {
                throw new RuntimeException('STARTTLS failed');
            }
            g1fb_smtp_cmd($fh, 'EHLO simonlabbe.fr', [250]);
        }
        g1fb_smtp_cmd($fh, 'AUTH LOGIN', [334]);
        g1fb_smtp_cmd($fh, base64_encode($user), [334]);
        g1fb_smtp_cmd($fh, base64_encode($pass), [235]);
        g1fb_smtp_cmd($fh, "MAIL FROM:<$from>", [250]);
        g1fb_smtp_cmd($fh, "RCPT TO:<$to>", [250, 251]);
        g1fb_smtp_cmd($fh, 'DATA', [354]);

        $headers = [
            'Date: ' . date('r'),
            'From: =?UTF-8?B?' . base64_encode($fromName) . "?= <$from>",
            "To: <$to>",
            'Subject: =?UTF-8?B?' . base64_encode($subject) . '?=',
            'Message-ID: <' . bin2hex(random_bytes(12)) . '.g1fb@simonlabbe.fr>',
            'MIME-Version: 1.0',
            'Auto-Submitted: auto-generated',
            'Content-Type: text/plain; charset=UTF-8',
            'Content-Transfer-Encoding: base64',
        ];
        // Validated by FILTER_VALIDATE_EMAIL, no CR/LF: safe as a header.
        if ($replyTo !== null) $headers[] = "Reply-To: <$replyTo>";

        // Base64 body: a line holding a lone "." cannot end the DATA early.
        g1fb_smtp_cmd($fh, implode("\r\n", $headers) . "\r\n\r\n"
            . chunk_split(base64_encode($text), 76, "\r\n") . '.', [250]);
        fwrite($fh, "QUIT\r\n");
        fclose($fh);
        return '';
    } catch (Throwable $e) {
        if (is_resource($fh)) fclose($fh);
        return $e->getMessage();
    }
}

/**
 * One mail for the messages of $day that were stored but not mailed, once.
 * Counts and types only: nothing a sender wrote goes into it.
 */
function g1fb_summary(string $day): void
{
    $c = json_decode((string) @file_get_contents(G1FB_DIR . "/count/mailed-$day.json"), true);
    $over = (int) ($c['n'] ?? 0) - G1FB_DAY_MAIL;
    if ($over <= 0) return;
    $mark = @fopen(G1FB_DIR . "/count/summary-$day.json", 'x');
    if ($mark === false) return;   // already sent
    fwrite($mark, '{"n":' . $over . '}');
    fclose($mark);

    $types = array_fill_keys(array_keys(G1FB_TYPES), 0);
    $total = 0;
    $file = G1FB_DIR . '/feedback-' . substr($day, 0, 7) . '.jsonl';
    foreach (@file($file, FILE_IGNORE_NEW_LINES | FILE_SKIP_EMPTY_LINES) ?: [] as $line) {
        $e = json_decode($line, true);
        if (!is_array($e) || !str_starts_with((string) ($e['received'] ?? ''), $day)) continue;
        $total++;
        if (isset($types[$e['type'] ?? ''])) $types[$e['type']]++;
    }
    $split = implode(', ', array_map(fn ($t, $n) => "$n " . strtolower(G1FB_TYPES[$t]), array_keys($types), $types));

    $text = "On $day, $total message(s) were stored ($split).\n"
        . 'The first ' . G1FB_DAY_MAIL . " were mailed one by one; $over more were only stored.\n\n"
        . "Read them on the server:\n  sudo -u www php " . G1FB_DIR . "/read.php $total\n";
    $err = g1fb_mail(g1fb_config(), "[G1 feedback] Daily summary $day: $over more message(s)", $text, null);
    if ($err !== '') g1fb_log('mail.log', "summary for $day failed: $err");
}

function g1fb_notify(array $e): void
{
    $label = G1FB_TYPES[$e['type']];
    $first = g1fb_clean_line($e['message'], 70);
    $subject = "[G1 feedback] $label - $first";

    $lines = [
        "Type: $label",
        'Rating: ' . ($e['rating'] === null ? '-' : str_repeat('*', $e['rating']) . " ({$e['rating']}/5)"),
        'Reply to: ' . ($e['email'] ?? '- (no address given)'),
    ];
    if ($e['tech'] !== null) {
        foreach ($e['tech'] as $k => $v) $lines[] = ucfirst($k) . ": $v";
    } else {
        $lines[] = 'Technical details: not attached';
    }
    $lines[] = "Received: {$e['received']}";
    $lines[] = "Id: {$e['id']}";
    $text = implode("\n", $lines) . "\n\n" . $e['message'] . "\n\n--\n"
        . "Stored in " . G1FB_DIR . '/feedback-' . date('Y-m') . ".jsonl\n";

    $err = '';
    for ($try = 1; $try <= 2; $try++) {
        if ($try > 1) sleep(3);
        $err = g1fb_mail(g1fb_config(), $subject, $text, $e['email']);
        if ($err === '') return;
    }
    g1fb_log('mail.log', "mail failed for {$e['id']}: $err");
}

/* ----------------------------------------------------------- daily job */

/**
 * Run once a day by cron, as www: the retention purge must not wait for the
 * next message, the short-lived folders are swept even when idle, and the
 * messages that went past the daily mail cap get their summary.
 */
function g1fb_daily(): int
{
    if (function_exists('posix_geteuid') && posix_geteuid() === 0) {
        fwrite(STDERR, "run it as www: sudo -u www php feedback.php daily\n");
        return 1;
    }
    if (!is_dir(G1FB_DIR) || !is_writable(G1FB_DIR)) return 1;
    g1fb_purge();
    // Yesterday's summary, and the day before in case a run was missed.
    for ($back = 2; $back >= 1; $back--) g1fb_summary(date('Y-m-d', strtotime("-$back day")));
    g1fb_sweep(G1FB_DIR . '/rate', G1FB_DAY);
    g1fb_sweep(G1FB_DIR . '/count', 3 * G1FB_DAY);
    g1fb_sweep(G1FB_DIR . '/ids', 30 * G1FB_DAY);
    g1fb_sweep(G1FB_DIR . '/pow', 0);   // mtime = expiry: past it, spent for good
    return 0;
}

/* ---------------------------------------------------------------- main */

// Included with G1FB_LIBRARY defined (an SMTP check run under PHP-FPM, for
// instance): the functions only, no request handled.
if (defined('G1FB_LIBRARY')) return;

if (PHP_SAPI === 'cli') {
    if (($argv[1] ?? '') === 'daily') exit(g1fb_daily());
    fwrite(STDERR, "usage: sudo -u www php feedback.php daily\n");
    exit(1);
}

$ip = (string) ($_SERVER['REMOTE_ADDR'] ?? '');

if (($_SERVER['REQUEST_METHOD'] ?? '') === 'GET' && ($_GET['action'] ?? '') === 'challenge') {
    if (!g1fb_rate_ok($ip, 'challenge', G1FB_CHALLENGES)) g1fb_reply(429);
    try {
        $puzzle = g1fb_pow_issue();
    } catch (Throwable $e) {
        g1fb_log('error.log', $e->getMessage());
        g1fb_reply(503);
    }
    header('Content-Type: application/json');
    header('Cache-Control: no-store');
    header('X-Content-Type-Options: nosniff');
    echo json_encode($puzzle);
    exit;
}

if (($_SERVER['REQUEST_METHOD'] ?? '') !== 'POST') g1fb_reply(405);

// Refuse a declared oversized body before reading a byte of it.
if ((int) ($_SERVER['CONTENT_LENGTH'] ?? 0) > G1FB_MAX_BODY) g1fb_reply(413);

if (!g1fb_rate_ok($ip)) g1fb_reply(429);

if (stripos((string) ($_SERVER['CONTENT_TYPE'] ?? ''), 'application/json') !== 0) g1fb_reply(415);

// A chunked body carries no length: read one byte past the limit to tell.
$raw = (string) file_get_contents('php://input', false, null, 0, G1FB_MAX_BODY + 1);
if (strlen($raw) > G1FB_MAX_BODY) g1fb_reply(413);

try {
    $in = json_decode($raw, true, 8, JSON_THROW_ON_ERROR);
} catch (JsonException) {
    g1fb_reply(400);
}
if (!is_array($in)) g1fb_reply(400);

// Honeypot: the app never fills "website". Whoever does gets a polite
// success and nothing is stored or mailed.
if (isset($in['website']) && $in['website'] !== '' && $in['website'] !== null) {
    g1fb_log('honeypot.log', 'honeypot hit');
    g1fb_reply(200);
}

// Proof of work. 403 tells the app to fetch a fresh challenge and retry.
try {
    $why = g1fb_pow_check($in['challenge'] ?? null, $in['nonce'] ?? null);
} catch (Throwable $e) {
    g1fb_log('error.log', $e->getMessage());
    g1fb_reply(503);
}
if ($why !== '') {
    g1fb_log('pow.log', "rejected: $why");
    g1fb_reply(403);
}

$entry = g1fb_validate($in);
if ($entry === null) g1fb_reply(400);

if (!is_dir(G1FB_DIR) || !is_writable(G1FB_DIR)) g1fb_reply(503);
// Never fill the server's disk: whatever the cause, stop storing in time.
$free = @disk_free_space(G1FB_DIR);
if ($free !== false && $free < G1FB_MIN_FREE) g1fb_reply(503);

// A retry of something already stored: same answer, nothing done twice.
if (!g1fb_first_time($entry['id'])) g1fb_reply(200);

// Daily limits on what is really stored, the address first: one that is
// over its own limit must not use up its neighbours' share as well.
// 429 is not final for the app: it keeps the message and tries later.
if (!g1fb_rate_ok($ip, 'day', G1FB_PER_IP_DAY, G1FB_DAY)
    || !g1fb_rate_ok($ip, 'net', G1FB_PER_NET_DAY, G1FB_DAY, true)) {
    @unlink(G1FB_DIR . '/ids/' . $entry['id']);   // let a later retry through
    g1fb_reply(429);
}
if (!g1fb_store($entry)) {
    @unlink(G1FB_DIR . '/ids/' . $entry['id']);
    g1fb_reply(503);
}

// Answer the app now; the mail can take its few seconds afterwards.
ignore_user_abort(true);
g1fb_reply(200, false);
if (function_exists('fastcgi_finish_request')) fastcgi_finish_request();

// Past the cap, the daily job sends one summary instead.
if (g1fb_count('mailed') <= G1FB_DAY_MAIL) g1fb_notify($entry);
