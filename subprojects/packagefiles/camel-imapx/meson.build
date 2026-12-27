# Laid over Evolution Data Server's source, which builds with CMake: Camel's IMAP provider alone, against the installed
# Camel. Its headers are all public.
project('evolution-data-server', 'c')

gnome = import('gnome')
camel_dep = dependency('camel-1.2')
dependencies = [
    camel_dep,
    dependency('gio-unix-2.0'),
    dependency('libedataserver-1.2'),
    dependency('libical-glib')
]

imapx = 'src/camel/providers/imapx'

tokenise = custom_target('camel-imapx-tokenise',
    input: imapx / 'camel-imapx-tokens.txt',
    output: 'camel-imapx-tokenise.h',
    command: [find_program('gperf'), '-H', 'imapx_hash', '-N', 'imapx_tokenise_struct', '-L', 'ANSI-C', '-o', '-t',
              '-k1,$', '@INPUT@', '--output-file=@OUTPUT@']
)

sources = []
foreach name : [
    'provider', 'command', 'conn-manager', 'folder', 'input-stream', 'job', 'list-response', 'logger', 'mailbox',
    'message-info', 'namespace', 'namespace-response', 'server', 'settings', 'status-response', 'store',
    'store-summary', 'summary', 'utils'
]
    sources += imapx / 'camel-imapx-@0@.c'.format(name)
endforeach

# Where Mail installs it. The Flatpak puts it in place of the system's; installed elsewhere, nothing loads it
install_dir = get_option('libdir') / 'com.oculusdesktop.mail' / 'camel-providers'

imapx_provider = shared_module('camelimapx', sources, tokenise,
    dependencies: dependencies,
    include_directories: include_directories('.', imapx),
    c_args: ['-DG_LOG_DOMAIN="camel-imapx-provider"', '-DLIBICAL_GLIB_UNSTABLE_API', '-Wno-deprecated-declarations'],
    install: true,
    install_dir: install_dir
)
install_data(imapx / 'libcamelimapx.urls', install_dir: install_dir)
