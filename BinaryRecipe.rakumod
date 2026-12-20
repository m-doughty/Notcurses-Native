=begin pod

=head1 NAME

BinaryRecipe.rakumod - the part of the Notcurses::Native build that the
prebuilt binary packs are built to agree with

=head1 DESCRIPTION

Build.rakumod loads this file from its own directory before it declares
C<class Build>, and composes the role below into that class, so every
method here is called on C<Build> exactly as if it were written there.
Nothing else loads it, and it is not a module: it is not in META6.json's
C<provides>, and C<use> cannot find it.

The build is split in two because of how a release decides whether it
needs new binary packs. shigur.json's C<binary-tag> stage lists the
files the packs are made from (its C<inputs>). A release reuses the
existing binary tag only when none of those files changed since the
commit that tag points at; any change cuts a new tag and rebuilds every
pack, which takes hours. This file is one of the inputs. Build.rakumod
is not, so a change to how the dist installs a pack does not rebuild
the packs.

What belongs here is anything whose change would change the bytes of a
pack, or that a pack is built to agree with, so that changing it without
new packs would break or quietly degrade a prebuilt install:

=item where the packs are published, which platforms have one, and what
each platform's archive is called (the build lanes in
.github/workflows/release.yml upload under these names);

=item the oldest glibc the Linux glibc packs load on (they are built in
manylinux_2_28 containers);

=item the perf shim's file name, the name of its C<.srchash> sidecar and
the source file the sidecar records, which every build lane writes into
its pack;

=item the command that compiles the shim. The build lanes compile the
packed shim with the same link model: the same install name or soname,
the same run path and the same way of resolving the notcurses symbols,
plus what their platform needs (the macOS lanes add the deployment
target, the Windows lanes kernel32). The sidecar records only the
shim's source, so the compile command is covered by the binary tag
instead: the
locally compiled shims Build.rakumod caches are keyed by binary tag and
source hash, and a new tag is what tells an installer that a shim
compiled under the old flags is stale.

Everything else stays in Build.rakumod: platform detection, the
download, checksum verification, extraction, alias normalisation,
staging, the source build and the shim's freshness check and cache.
Those act on whatever a pack contains; changing them does not change a
pack, and the verify lanes in .github/workflows/ci.yml install the
current packs with them on every branch push and pull request.

Editing this file means the next release builds new binary packs. That
is the point: do not move code here unless a pack has to change with it,
and do not move code out of here unless no pack depends on it.

=end pod

#| The pack contract: composed into C<class Build> by Build.rakumod.
role BinaryRecipe {

	# --- Where the packs live and what they are called --------------------

	my constant $DEFAULT-BASE-URL =
		'https://github.com/m-doughty/Notcurses-Native/releases/download';

	# Minimum glibc the prebuilt Linux archives are compatible with.
	# The CI workflow builds inside manylinux_2_28 containers (RHEL 8
	# baseline, glibc 2.28); libnotcurses + sibling ffmpeg dylibs only
	# reference GLIBC_2.28-or-older versioned symbols, so they load
	# on every glibc Linux distro under active maintenance in 2026
	# (RHEL 8+ / Ubuntu 18.10+ / Debian 10+). Bump in lockstep with
	# the manylinux baseline if we ever rebase onto manylinux_2_34
	# (RHEL 9, glibc 2.34).
	my constant $MIN-GLIBC = v2.28;

	# Map (platform key) → platform slug used in release artefact
	# filenames + cache paths.
	#
	# Key shape:
	#   * non-Linux: "<os>-<hardware>"           (e.g. "darwin-arm64")
	#   * Linux:     "<os>-<hardware>-<libc>"    (e.g. "linux-x86_64-musl")
	# `!detect-libc` only inspects the libc on Linux; everywhere else
	# the key is just `os-hardware`.
	#
	# macOS x86_64 is built on an arm64 GHA runner under Rosetta 2
	# (GitHub's `macos-13` native-x86_64 runner is deprecated and
	# arm64-with-Rosetta is the long-lived option); clang under
	# Rosetta emits ordinary x86_64 Mach-O that runs natively on real
	# Intel Macs and Hackintoshes. macOS x86_64 deployment target is
	# pinned at 10.15 (Catalina) so the artefact loads on every Intel
	# Mac Apple supports back to ~2012 hardware.
	#
	# Linux glibc lanes use manylinux_2_28 (RHEL 8, glibc 2.28 floor);
	# musl lanes use alpine:3.20 (musl 1.2.5 headers, 1.20+ runtime
	# floor).
	# Typed `Str` so missing-key lookups return the Str type object
	# (not Any), which satisfies `detect-platform`'s `--> Str` return
	# constraint and lets `without $plat { ... }` fire for any
	# genuinely-novel platform combo we don't ship binaries for.
	my Str %PLATFORM-SLUGS =
		'darwin-arm64'          => 'macos-arm64',
		'darwin-x86_64'         => 'macos-x86_64',
		'linux-x86_64-glibc'    => 'linux-x86_64-glibc',
		'linux-x86_64-musl'     => 'linux-x86_64-musl',
		'linux-aarch64-glibc'   => 'linux-aarch64-glibc',
		'linux-aarch64-musl'    => 'linux-aarch64-musl',
		'win32-x86_64'          => 'windows-x86_64',
		'win32-aarch64'         => 'windows-arm64',
		'mswin32-x86_64'        => 'windows-x86_64',
		'mswin32-aarch64'       => 'windows-arm64',
	;

    #| The GitHub Releases download root the packs are published under
    #| (overridable at install time with NOTCURSES_NATIVE_BINARY_URL).
	method !default-base-url(--> Str) {
		$DEFAULT-BASE-URL
	}

    #| The oldest glibc the Linux glibc packs load on: see $MIN-GLIBC.
	method !min-glibc(--> Version) {
		$MIN-GLIBC
	}

    #| Platform key → pack slug: see %PLATFORM-SLUGS. The typed hash
    #| itself, so a missing key still reads back as the Str type object.
	method !platform-slugs(--> Hash) {
		%PLATFORM-SLUGS
	}

    #| The release asset a platform's pack is published as: a .zip on
    #| Windows, a .tar.gz everywhere else.
	method !artifact-name(Str $plat --> Str) {
		my Str $archive-ext = $plat.starts-with('windows') ?? 'zip' !! 'tar.gz';
		"notcurses-$plat.$archive-ext";
	}

	# --- The perf shim ----------------------------------------------------

    #| The shim's C source in the dist. Its SHA-256 is what every pack's
    #| sidecar records and what Build.rakumod's freshness check compares.
	method !shim-source($dist-path --> Str) {
		"$dist-path/src/notcurses_native_shim.c"
	}

    #| The shim's file name in a pack and in the stage.
	method !shim-filename(Str $ext --> Str) {
		"libnotcurses_native_shim.$ext"
	}

    #| The sidecar beside the shim holding the hex SHA-256 of the source
    #| it was compiled from.
	method !shim-sidecar-filename(Str $ext --> Str) {
		"libnotcurses_native_shim.$ext.srchash"
	}

    #|( The command that compiles the shim at install time, for the OS
        named by $os (C<$*KERNEL.name.lc>): $src compiled against the
        notcurses headers in $inc into $tmp. On Linux it links against the
        libnotcurses-core staged in $stage; on Windows against
        $import-lib, the import library a source build leaves behind.
        The build lanes compile the packed shim with the same link
        model, so a change here needs new packs. )
	method !shim-compile-command(Str $os, Str :$inc!, Str :$src!,
	                             IO::Path :$tmp!, IO::Path :$stage!,
	                             :$import-lib --> List) {
		# darwin is tested first: /win/ matches it too.
		my @cmd = do given $os {
			when /darwin/ {
				# -headerpad_max_install_names: reserve generous load-
				# command padding so any future install_name_tool -id
				# call (e.g. moving the shim to an absolute staged
				# path) doesn't fail with "larger updated load
				# commands do not fit". Note: Build.rakumod's
				# !rewrite-macos-install-names explicitly skips the
				# shim today — this is belt-and-braces for future
				# relocators.
				'cc', '-O2', '-dynamiclib', '-fPIC',
				'-Wl,-headerpad_max_install_names',
				'-install_name', "\@loader_path/libnotcurses_native_shim.dylib",
				'-undefined', 'dynamic_lookup',
				"-I$inc",
				'-o', $tmp.Str, $src;
			}
			when /win/ {
				# Link against the import lib !try-compile-shim found.
				# Windows DLL search at runtime finds
				# libnotcurses-core.dll as a sibling in the same staged
				# dir.
				'cc', '-O2', '-shared',
				"-I$inc",
				'-o', $tmp.Str, $src,
				$import-lib;
			}
			default {
				# Linux: explicit link against the staged
				# libnotcurses-core, RPATH '$ORIGIN' so at runtime
				# the shim resolves its NEEDED entry to its own
				# sibling (our patched libnotcurses-core.so).
				# Mirror Vips-Native's shim-build pattern. An
				# earlier version used `-Wl,--unresolved-symbols=
				# ignore-in-shared-libs` to defer to runtime; that
				# flag only suppresses errors from shared-lib deps
				# we link against, not from our own object file's
				# undefined references to notcurses symbols — so
				# ld correctly rejected the link.
				'cc', '-O2', '-shared', '-fPIC',
				"-I$inc",
				"-L$stage", '-lnotcurses-core',
				'-Wl,-soname,libnotcurses_native_shim.so',
				"-Wl,-rpath,\$ORIGIN",
				'-o', $tmp.Str, $src;
			}
		};
		@cmd.List
	}
}
