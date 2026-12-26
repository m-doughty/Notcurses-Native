use NativeCall;
use Notcurses::Native::Types;
use Notcurses::Native::Str;

#|( Test-only stdout/stderr redirection for the C<xt/> terminal-dependent
    suite. This is test support, not library surface — it ships inside the
    dist's own namespace (rather than under C<t/lib>) deliberately, so that
    C<zef install>'s test phase precompiles it as part of C<lib/> staging
    before any test file runs. A C<t/lib> CompUnit repo starts cold on a
    fresh C<zef install> and races when parallel test files each pull in
    the fixture's dependency chain, which can fail the install outright;
    moving test support into C<lib/> under a C<::Test> namespace is the
    fleet-wide fix for that failure class. )
unit module Notcurses::Native::Test::Helper;

# Redirect stdout/stderr to /dev/null so notcurses terminal escape
# sequences don't corrupt the TAP stream. Reroute Raku's $*OUT to
# the saved stdout fd so TAP output still works.

# A bare `is native` resolves against the running executable's symbol table.
# That finds libc on POSIX, but MoarVM.exe exports no dup/dup2/open, so every
# xt file died at compile time with "Cannot locate symbol 'dup' in native
# library ''". Name the C runtime explicitly — libc-name() is the same
# resolver Notcurses::Native::Str uses, and returns ucrtbase.dll on Windows.
# The UCRT also renames the POSIX I/O entry points with a leading underscore;
# the unprefixed spellings genuinely do not exist there.
my constant DUP-SYM   = $*DISTRO.is-win ?? '_dup'   !! 'dup';
my constant DUP2-SYM  = $*DISTRO.is-win ?? '_dup2'  !! 'dup2';
my constant OPEN-SYM  = $*DISTRO.is-win ?? '_open'  !! 'open';

sub dup(int32 --> int32) is native(&libc-name) is symbol(DUP-SYM) { * }
sub dup2(int32, int32 --> int32) is native(&libc-name) is symbol(DUP2-SYM) { * }
sub open_c(Str, int32 --> int32) is native(&libc-name) is symbol(OPEN-SYM) { * }
sub close_c(int32 --> int32) is native(&libc-name) is symbol('close') { * }
sub fopen(Str, Str --> Pointer) is native(&libc-name) is export { * }

# $*DISTRO.is-win, not a /win/ match on the kernel name: "darwin"
# contains "win", so macOS used to open a file literally called NUL in
# the working directory and hand notcurses that instead of /dev/null.
# INIT reads the path before the module's mainline runs.
my constant NULL-PATH = $*DISTRO.is-win ?? 'NUL' !! '/dev/null';
my constant O_WRONLY = 1;

# Skipped entirely on Windows. MoarVM keeps its own private CRT descriptor
# table, and dup2()-ing beneath it silently costs us the TAP stream: every xt
# file ran green and emitted zero bytes, which prove6 reports as "Dubious ...
# No subtests run". Nothing is lost by skipping — test-init-nc and
# test-init-direct hand notcurses a NUL FILE* directly, so its escape
# sequences never reach stdout on Windows in the first place. Same reasoning,
# and the same conclusion, as Selkie::Test::Snapshot.
#
# INIT rather than mainline: a mainline `dup(1)` executes during
# PRECOMPILATION, in a child process, and gets baked into the precomp
# artifact — so in the process that actually runs the tests it never runs at
# all, and the redirect silently does nothing.
INIT {
	unless $*DISTRO.is-win {
		my int32 $saved-stdout = -1;
		my int32 $null-fd = -1;
		LEAVE {
			close_c($null-fd) if $null-fd >= 0;
			close_c($saved-stdout) if $saved-stdout >= 0;
		}
		$saved-stdout = dup(1);
		die 'Test::Helper could not save stdout' if $saved-stdout < 0;
		$null-fd = open_c(NULL-PATH, O_WRONLY);
		die "Test::Helper could not open {NULL-PATH} for writing" if $null-fd < 0;

		# Open the TAP stream before touching stdout, without truncating
		# an inherited regular file. The native opens above occupy fd 2
		# if it was inherited closed, so the TAP handle cannot take it.
		my IO::Handle $tap-output;
		for "/dev/fd/$saved-stdout", "/proc/self/fd/$saved-stdout" -> $path {
			with try open($path, :mode<wo>, :append) {
				$tap-output = $_;
				last;
			}
		}

		# A socket-backed stdout cannot be reopened on Linux. In that
		# case keep fd 1 available for TAP and redirect stderr alone.
		if $tap-output.defined {
			die 'Test::Helper could not redirect stdout' unless dup2($null-fd, 1) == 1;
		}
		unless dup2($null-fd, 2) == 2 {
			my Bool $restored = !$tap-output.defined || dup2($saved-stdout, 1) == 1;
			die ($restored ?? 'Test::Helper could not redirect stderr'
				!! 'Test::Helper could not redirect stderr or restore stdout');
		}
		# Either spare may have occupied an inherited closed fd 2.
		# Its ownership now belongs to the redirected stderr.
		$null-fd = -1 if $null-fd == 2;
		$saved-stdout = -1 if $saved-stdout == 2;
		$*OUT = $tap-output if $tap-output.defined;
	}
}

# fopen(3) the null device, or die: a NULL FILE* would reach notcurses
# through a Scalar container, and a NativeCall site whose first call
# gets an undefined pointer that way passes NULL on every later call.
my sub open-null-device(Str:D $caller --> Pointer) {
	my Pointer $devnull = fopen(NULL-PATH, 'w');
	die "$caller: could not open {NULL-PATH} for writing"
		unless $devnull.defined && +$devnull;
	$devnull
}

#|( Start notcurses with C<$opts>, writing to the null device. Answers
    the handle and the C<FILE*> it writes to. Dies if the null device
    cannot be opened. )
sub test-init-nc(NotcursesOptions $opts --> List) is export {
	my Pointer $devnull = open-null-device('test-init-nc');

	use Notcurses::Native;
	my $nc = notcurses_init($opts, $devnull);
	($nc, $devnull)
}

#|( Start direct mode writing to the null device. Answers the handle and
    the C<FILE*>. Dies if the null device cannot be opened. )
sub test-init-direct( --> List) is export {
	my Pointer $devnull = open-null-device('test-init-direct');

	use Notcurses::Native::Direct;
	my $ncd = ncdirect_core_init(Str, $devnull, 0);
	($ncd, $devnull)
}
