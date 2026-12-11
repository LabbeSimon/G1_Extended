<?php
/**
 * G1 Extended feedback — private configuration.
 * Installed as /www/private/simonlabbe.fr/g1-feedback/config.php
 * (owner root, group www, mode 640). Never inside the web root.
 *
 * SMTP: the same group.rayor.fr account project.simonlabbe.fr/todo uses
 * (see /www/wwwroot/project.simonlabbe.fr/todo/config.php for the
 * password). Swap in a dedicated mailbox when one exists.
 * smtp_verify = true: group.rayor.fr serves its full Let's Encrypt chain,
 * so the certificate is checked and the password never goes to whoever
 * answers on the way. Keep it on.
 */
return [
    'smtp_host'      => 'group.rayor.fr',
    'smtp_port'      => 465,
    'smtp_secure'    => 'ssl',
    'smtp_verify'    => true,
    'smtp_user'      => 'CHANGE_ME@group.rayor.fr',
    'smtp_pass'      => 'CHANGE_ME',

    // Never the user's address: theirs only goes in Reply-To.
    'mail_from'      => 'g1-feedback@group.rayor.fr',
    'mail_from_name' => 'G1 Extended feedback',
    'mail_to'        => 'contact@simonlabbe.fr',

    // Generate both with: php -r 'echo bin2hex(random_bytes(32)), "\n";'
    'ip_salt'        => 'CHANGE_ME',   // hashes IPs in the rate-limit folder
    'pow_key'        => 'CHANGE_ME',   // signs proof-of-work challenges

    // Leading zero bits required (8..24). Each +1 doubles the phone's work;
    // 17 is about one second on a mid-range phone.
    'pow_difficulty' => 17,
];
