project(
    'com.oculusdesktop.mail',
    'vala', 'c',
    version: '27.0',
    meson_version: '>= 0.63.0'
)

gnome = import('gnome')
i18n = import('i18n')

add_project_arguments(['--vapidir', join_paths(meson.current_source_dir(), 'vapi')], language: 'vala')

glib_dep = dependency('glib-2.0')
gobject_dep = dependency('gobject-2.0')
gtk_dep = dependency('gtk4', version: '>= 4.14')
granite_dep = dependency('granite-9')
adw_dep = dependency('libadwaita-1', version: '>= 1.5') # only where Granite has nothing
gee_dep = dependency('gee-0.8')
json_dep = dependency('json-glib-1.0')
sqlite_dep = dependency('sqlite3')
camel_dep = dependency('camel-1.2', version: '>= 3.58', required: false)
if camel_dep.found()
    add_project_arguments('--define=HAS_CAMEL_3_58', language: 'vala')
else
    camel_dep = dependency('camel-1.2', version: '>= 3.28')
endif
libedataserver_dep = dependency('libedataserver-1.2', version: '>= 3.28')
libedataserverui_dep = dependency('libedataserverui4-1.0', version: '>=3.45.1')
webkit2_dep = dependency('webkitgtk-6.0')
webkit2_web_extension_dep = dependency('webkitgtk-web-process-extension-6.0')
libportal_dep = dependency('libportal')
libportal_gtk_dep = dependency('libportal-gtk4')
folks_dep = dependency('folks')
marble_dep = dependency('marble-9', version: '>= 27.0')
marble_core_dep = dependency('marble-core-1')
m_dep = meson.get_compiler('c').find_library('m')

webkit2_extension_path = join_paths(get_option('prefix'), get_option('libdir'), meson.project_name(), 'webkit2')

dependencies = [
    glib_dep,
    gobject_dep,
    gtk_dep,
    granite_dep,
    adw_dep,
    gee_dep,
    json_dep,
    sqlite_dep,
    camel_dep,
    libedataserver_dep,
    libedataserverui_dep,
    libportal_dep,
    libportal_gtk_dep,
    webkit2_dep,
    folks_dep,
    marble_dep,
    marble_core_dep,
    m_dep
]

asresources = gnome.compile_resources(
    'as-resources', 'data/' + meson.project_name() + '.gresource.xml',
    source_dir: 'data',
    c_name: 'as'
)

extension_dependencies = [
    glib_dep,
    gobject_dep,
    gee_dep,
    webkit2_web_extension_dep
]

add_global_arguments([
        '-DGETTEXT_PACKAGE="@0@"'.format(meson.project_name())
    ],
    language:'c'
)

gnome.post_install(glib_compile_schemas: true)

config_data = configuration_data()
config_data.set('GETTEXT_PACKAGE', meson.project_name())
config_data.set('LOCALEDIR', join_paths(get_option('prefix'), get_option('localedir')))

config_file = configure_file(
    input: 'Config.vala.in',
    output: '@BASENAME@',
    configuration: config_data
)

subdir('src')
subdir('webkit-extension')
subdir('data')
subdir('po')
if get_option('documentation')
    subdir('docs')
endif

# Tests of the parts with no UI. Defined here, not in tests/, because valac can't compile a source from a sibling folder.
# GSettings stays in memory and reads the schemas compiled here
test_schemas = custom_target('test-schemas',
    output: 'gschemas.compiled',
    depend_files: files('data/com.oculusdesktop.mail.gschema.xml', 'data/io.elementary.mail.gschema.xml'),
    command: [find_program('glib-compile-schemas'), '--targetdir=@OUTDIR@', meson.project_source_root() / 'data'],
    build_by_default: true
)

test('settings-migration',
    executable('settings-migration-test',
        files('tests/SettingsMigrationTest.vala', 'src/SettingsMigration.vala'),
        dependencies: [glib_dep, gobject_dep, dependency('gio-2.0')]
    ),
    depends: test_schemas,
    env: ['GSETTINGS_BACKEND=memory', 'GSETTINGS_SCHEMA_DIR=' + meson.current_build_dir()]
)

test('conversation-list-store',
    executable('conversation-list-store-test',
        files('tests/ConversationListStoreTest.vala', 'src/ConversationList/ConversationListStore.vala'),
        dependencies: [glib_dep, gobject_dep, dependency('gio-2.0')]
    )
)

test('reply-headers',
    executable('reply-headers-test',
        files('tests/ReplyHeadersTest.vala', 'src/ReplyHeaders.vala'),
        dependencies: [glib_dep, gobject_dep]
    )
)

# The program's own sources, driven by tests/ProgramTest.vala and tests/AppTest.vala. Its main() is renamed out of the way, and
# tests/entry.c calls the test's instead.
test_entry = static_library('test-entry', 'tests/entry.c', build_by_default: false)

program_test_sources = []
foreach source : vala_files
    program_test_sources += source
endforeach

test('program',
    executable('program-test',
        program_test_sources,
        files('tests/ProgramTest.vala'),
        config_file,
        asresources,
        dependencies: dependencies,
        c_args: ['-Dmain=mail_program_main', '-DWEBKIT_EXTENSION_PATH="' + webkit2_extension_path + '"'],
        link_whole: test_entry,
        build_by_default: false
    ),
    env: ['GSETTINGS_BACKEND=memory', 'GSETTINGS_SCHEMA_DIR=' + meson.current_build_dir()],
    depends: test_schemas
)

# Camel's IMAP provider with bulk fetching (subprojects/evolution-data-server.wrap), and for the app test a folder of
# providers that has it in place of the system's
imapx = subproject('evolution-data-server').get_variable('imapx_provider')
imapx_urls = meson.project_source_root() / 'subprojects/evolution-data-server/src/camel/providers/imapx/libcamelimapx.urls'
camel_providers = custom_target('camel-providers',
    output: 'camel-providers',
    command: [find_program('tests/camel-providers.sh'),
              dependency('camel-1.2').get_variable('camel_providerdir'), imapx.full_path(), imapx_urls, '@OUTPUT@'],
    depends: imapx,
    build_by_default: true
)

# The whole program against a private session bus, a real source registry and a fake IMAP server on 127.0.0.1
test('app',
    executable('app-test',
        program_test_sources,
        files('tests/AppTest.vala'),
        config_file,
        asresources,
        dependencies: dependencies,
        c_args: ['-Dmain=mail_program_main', '-DWEBKIT_EXTENSION_PATH="' + webkit2_extension_path + '"'],
        link_whole: test_entry,
        build_by_default: false
    ),
    env: [
        'GSETTINGS_BACKEND=memory',
        'GSETTINGS_SCHEMA_DIR=' + meson.current_build_dir(),
        'MAIL_TEST_DATA=' + meson.current_source_dir() / 'tests',
        'WEBKIT_EXTENSION_PATH=' + meson.current_build_dir() / 'webkit-extension',
        'EDS_CAMEL_PROVIDER_DIR=' + meson.current_build_dir() / 'camel-providers'
    ],
    depends: [test_schemas, webkit_extension, camel_providers],
    is_parallel: false,
    timeout: 300
)
