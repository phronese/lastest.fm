#!/bin/bash
# Fails when a file that could be committed seems to hold personal data or a key.
# Usage: scripts/check-personal-data.sh [folder]   (default: the repository)
# Prints file, line and kind of each hit, never the value, so CI logs stay clean.
set -euo pipefail
cd "${1:-$(dirname "$0")/..}"

# Tracked and untracked files that Git does not ignore. Without a repository: everything except build outputs
# and the files .gitignore keeps out for holding keys.
list_files() {
  if [ "$(git rev-parse --show-toplevel 2>/dev/null)" = "$(pwd -P)" ]; then
    git ls-files -z --cached --others --exclude-standard
  else
    find . \( -name .git -o -name .build -o -name build -o -name DerivedData -o -name '*.app' \) -prune \
      -o -type f ! -name .DS_Store ! -name Secrets.generated.swift ! -name .env ! -name '.env.*' \
      ! -name '*.xcconfig.local' -print0
  fi
}

list_files | perl -0 -e '
use strict;
use warnings;

my ($hits, $files) = (0, 0);

sub hit { my ($file, $line, $kind) = @_; print "$file:$line: $kind\n"; $hits++ }

# Made-up values use few different characters, such as all zeros or "abababab".
sub made_up { my %seen; $seen{lc $_} = 1 for split //, $_[0]; return keys(%seen) < 6 }

my @names = <STDIN>;
chomp @names;
$/ = "\n";

for my $file (@names) {
    $file =~ s{^\./}{};
    next unless -f $file;
    $files++;
    my $base = $file =~ s{.*/}{}r;
    hit($file, 0, "database or event file") if -s $file && $base =~ /\.(db|sqlite3?|jsonl)$|\.db-/i;
    my $private = $base =~ /^(session|config)\.json$/i;
    my $binary = -B $file && -s $file;

    open(my $in, "<:raw", $file) or do { hit($file, 0, "cannot be read"); next };
    while (my $line = <$in>) {
        # Home folders. Shared and the CI user are nobody.
        while ($line =~ m{/Users/([A-Za-z0-9._-]+)}g) {
            hit($file, $., "home-folder path") unless $1 =~ /^(Shared|runner)$/;
        }
        next if $binary;

        # Addresses, except noreply ones, git remotes, reserved example domains and image names like a@2x.png.
        while ($line =~ /([A-Za-z0-9._%+-]+)\@([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,})/g) {
            my ($who, $where) = (lc $1, lc $2);
            next if $who =~ /no-?reply/ || $who eq "git" || $where =~ /noreply/;
            next if $where =~ /(^|\.)(example\.(com|org|net)|example|invalid|test)$/ || $where =~ /^\dx\./;
            hit($file, $., "email address");
        }

        # Device and hardware identifiers.
        while ($line =~ /(?<![0-9A-Fa-f-])([0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}|[0-9A-F]{8}-[0-9A-F]{16})(?![0-9A-Fa-f-])/g) {
            hit($file, $., "device-style UUID") unless made_up($1);
        }
        if ($line =~ /udid|device/i && $line =~ /(?<![0-9A-Fa-f])([0-9A-Fa-f]{40})(?![0-9A-Fa-f])/) {
            hit($file, $., "device id") unless made_up($1);
        }

        # Last.fm keys and session keys: 32 hex characters as a value. A request signature is not a secret.
        my $named = $line =~ /key|secret|token|session|\bsk\b/i;
        while ($line =~ /(?<![0-9A-Fa-f])([0-9A-Fa-f]{32})(?![0-9A-Fa-f])/g) {
            my ($value, $before) = ($1, substr($line, 0, $-[1]));
            next if made_up($value) || $before =~ /api_sig["\x27]?\s*[:=]\s*["\x27]?$/;
            my $assigned = $before =~ /[=:]\s*["\x27]?$/;
            hit($file, $., "possible API or session key") if $assigned || $named;
        }

        if ($private && $line =~ /"(?:[^"]*(?:key|secret|token)[^"]*|sk|default_user|name)"\s*:\s*"([^"]+)"/i) {
            my $value = $1;
            hit($file, $., "real-looking value in $base")
                unless made_up($value) || $value =~ /^<|^\$|your|example|placeholder|fake|test|dummy/i;
        }
    }
    close $in;
}

if (!$files) { print "No files to check.\n"; exit 2 }
if ($hits) { print "$hits hit(s) in $files files.\n"; exit 1 }
print "No personal data found in $files files.\n";
'
