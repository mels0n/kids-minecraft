#!/usr/bin/perl
# mc-zip.pl: write a zip archive of a directory tree using only core perl and gzip.
#
# Usage: mc-zip.pl <output.zip> <source-dir>
#
# The server image ships unzip but no zip tool and no perl zip modules, so the
# archive is assembled here: each file is deflated by `gzip -1 -n -c`, and the raw
# deflate stream plus the CRC-32 and size from the gzip trailer become a zip entry
# (data-descriptor form, so nothing is buffered). Entry names are paths relative to
# the source directory. Symlinks and non-regular files are skipped. Zip64 is not
# supported: any value that would not fit in 32 bits aborts with a non-zero exit.
use strict;
use warnings;

my $MAX = 0xFFFFFFFE;

my ($out, $src) = @ARGV;
die "usage: mc-zip.pl <output.zip> <source-dir>\n" unless defined $out && defined $src && @ARGV == 2;
die "mc-zip: not a directory: $src\n" unless -d $src;

sub walk {
    my ($dir, $rel, $acc) = @_;
    opendir(my $dh, $dir) or die "mc-zip: cannot read $dir: $!\n";
    my @names = sort grep { $_ ne '.' && $_ ne '..' } readdir($dh);
    closedir($dh);
    for my $n (@names) {
        my $path = "$dir/$n";
        my $r = length($rel) ? "$rel/$n" : $n;
        next if -l $path;
        if (-d $path) { walk($path, $r, $acc); }
        elsif (-f $path) { push @$acc, [$path, $r]; }
    }
}

sub dos_time {
    my ($mtime) = @_;
    my @t = localtime($mtime);
    my $year = $t[5] + 1900;
    $year = 1980 if $year < 1980;
    my $time = ($t[2] << 11) | ($t[1] << 5) | int($t[0] / 2);
    my $date = (($year - 1980) << 9) | (($t[4] + 1) << 5) | $t[3];
    return ($time, $date);
}

my @files;
walk($src, '', \@files);
die "mc-zip: more than 65535 files\n" if @files > 65535;

open(my $fh, '>', $out) or die "mc-zip: cannot write $out: $!\n";
binmode($fh);
my $pos = 0;
my @central;

sub emit {
    my ($bytes) = @_;
    print {$fh} $bytes or die "mc-zip: write failed: $!\n";
    $pos += length($bytes);
}

for my $f (@files) {
    my ($path, $name) = @$f;
    my @st = stat($path) or die "mc-zip: cannot stat $path: $!\n";
    my $usize = $st[7];
    die "mc-zip: $path is too large for zip32\n" if $usize > $MAX;
    my ($dtime, $ddate) = dos_time($st[9]);
    my $offset = $pos;
    die "mc-zip: archive exceeds 4 GiB (zip64 unsupported)\n" if $offset > $MAX;
    emit(pack('VvvvvvVVVvv', 0x04034b50, 20, 0x0808, 8, $dtime, $ddate, 0, 0, 0, length($name), 0) . $name);

    open(my $g, '-|', 'gzip', '-1', '-n', '-c', '--', $path) or die "mc-zip: cannot run gzip: $!\n";
    binmode($g);
    my $buf = '';
    my $head = 0;
    my $csize = 0;
    while (1) {
        my $n = read($g, my $chunk, 1048576);
        die "mc-zip: read failed: $!\n" unless defined $n;
        last if $n == 0;
        $buf .= $chunk;
        if (!$head) {
            next if length($buf) < 10;
            die "mc-zip: unexpected gzip header\n" unless substr($buf, 0, 4) eq "\x1f\x8b\x08\x00";
            $buf = substr($buf, 10);
            $head = 1;
        }
        if (length($buf) > 8) {
            my $emit_len = length($buf) - 8;
            emit(substr($buf, 0, $emit_len));
            $csize += $emit_len;
            $buf = substr($buf, $emit_len);
        }
    }
    close($g);
    die "mc-zip: gzip failed on $path\n" if $?;
    die "mc-zip: truncated gzip stream for $path\n" unless $head && length($buf) == 8;
    my ($crc, $isize) = unpack('VV', $buf);
    die "mc-zip: $path changed while being archived\n" if $isize != ($usize & 0xFFFFFFFF);
    die "mc-zip: compressed entry too large\n" if $csize > $MAX;
    emit(pack('VVVV', 0x08074b50, $crc, $csize, $usize));
    push @central, [$name, $dtime, $ddate, $crc, $csize, $usize, $offset, ($st[2] & 07777) | 0100000];
}

my $cd_start = $pos;
for my $c (@central) {
    my ($name, $dtime, $ddate, $crc, $csize, $usize, $offset, $mode) = @$c;
    emit(pack('VvvvvvvVVVvvvvvVV', 0x02014b50, (3 << 8) | 20, 20, 0x0808, 8, $dtime, $ddate,
        $crc, $csize, $usize, length($name), 0, 0, 0, 0, ($mode << 16), $offset) . $name);
}
my $cd_size = $pos - $cd_start;
die "mc-zip: archive exceeds 4 GiB (zip64 unsupported)\n" if $pos > $MAX;
emit(pack('VvvvvVVv', 0x06054b50, 0, 0, scalar(@central), scalar(@central), $cd_size, $cd_start, 0));
close($fh) or die "mc-zip: close failed: $!\n";
