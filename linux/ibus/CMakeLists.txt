cmake_minimum_required(VERSION 3.16)
project(misstype-ibus VERSION 0.1 LANGUAGES C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

include(GNUInstallDirs)
find_package(PkgConfig REQUIRED)
pkg_check_modules(IBUS REQUIRED ibus-1.0)

get_filename_component(MISSTYPE_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../.." ABSOLUTE)

# Directory holding libMisstypeCAPI.so (built by script/linux/build_capi.sh).
set(MISSTYPE_CAPI_DIR "" CACHE PATH "Directory containing libMisstypeCAPI.so")
if(NOT EXISTS "${MISSTYPE_CAPI_DIR}/libMisstypeCAPI.so")
    message(FATAL_ERROR "Set -DMISSTYPE_CAPI_DIR=<dir containing libMisstypeCAPI.so> (script/linux/build_capi.sh)")
endif()

# Resources installed by `cmake --install` (script/prepare_lexicon.py output), so
# the engine package is complete without the fcitx5 one.
set(MISSTYPE_LEXICON_DIR "${MISSTYPE_ROOT}/.cache/mcbopomofo" CACHE PATH "Directory with lexicon.tsv and toneless.tsv")

set(MISSTYPE_DATADIR "${CMAKE_INSTALL_FULL_DATADIR}/misstype")
set(MISSTYPE_CAPI_INSTALL_DIR "${CMAKE_INSTALL_FULL_LIBDIR}/misstype")
set(MISSTYPE_IBUS_EXEC "${CMAKE_INSTALL_FULL_LIBEXECDIR}/ibus-engine-misstype")

add_library(misstype-capi SHARED IMPORTED)
set_target_properties(misstype-capi PROPERTIES
    IMPORTED_LOCATION "${MISSTYPE_CAPI_DIR}/libMisstypeCAPI.so"
    IMPORTED_SONAME "libMisstypeCAPI.so")

add_executable(ibus-engine-misstype src/main.c src/engine.c src/config.c)
target_include_directories(ibus-engine-misstype PRIVATE
    "${MISSTYPE_ROOT}/Sources/CMisstype/include" ${IBUS_INCLUDE_DIRS})
target_compile_definitions(ibus-engine-misstype PRIVATE MISSTYPE_DATADIR="${MISSTYPE_DATADIR}")
target_compile_options(ibus-engine-misstype PRIVATE -Wall -Wextra)
target_link_libraries(ibus-engine-misstype PRIVATE ${IBUS_LIBRARIES} misstype-capi)
set_target_properties(ibus-engine-misstype PROPERTIES
    BUILD_RPATH "${MISSTYPE_CAPI_DIR}"
    INSTALL_RPATH "${MISSTYPE_CAPI_INSTALL_DIR}")

# Settings window (GTK4 over `misstypectl config`), shown by ibus-setup and GNOME
# Settings through the engine's <setup> element. Optional: without GTK4 the
# engine still reads the file (edit it with misstypectl config).
set(MISSTYPE_IBUS_SETUP_LINE "")
pkg_check_modules(GTK4 QUIET IMPORTED_TARGET gtk4)
if(GTK4_FOUND)
    add_executable(ibus-setup-misstype tools/setup.c)
    target_compile_options(ibus-setup-misstype PRIVATE -Wall -Wextra)
    target_link_libraries(ibus-setup-misstype PRIVATE PkgConfig::GTK4)
    install(TARGETS ibus-setup-misstype RUNTIME DESTINATION "${CMAKE_INSTALL_LIBEXECDIR}")
    set(MISSTYPE_IBUS_SETUP_LINE "      <setup>${CMAKE_INSTALL_FULL_LIBEXECDIR}/ibus-setup-misstype</setup>\n")
else()
    message(STATUS "GTK4 not found: ibus-setup-misstype not built (misstypectl config still works)")
endif()

configure_file(data/misstype.xml.in "${CMAKE_BINARY_DIR}/data/misstype.xml" @ONLY)

install(TARGETS ibus-engine-misstype RUNTIME DESTINATION "${CMAKE_INSTALL_LIBEXECDIR}")
install(FILES "${CMAKE_BINARY_DIR}/data/misstype.xml" DESTINATION "${CMAKE_INSTALL_DATADIR}/ibus/component")
install(PROGRAMS "${MISSTYPE_CAPI_DIR}/libMisstypeCAPI.so" DESTINATION "${CMAKE_INSTALL_LIBDIR}/misstype")
# The single-character 隨 icon the fcitx5 addon uses (engine icon, as in its inputmethod conf).
install(FILES "${MISSTYPE_ROOT}/linux/fcitx5/data/icons/misstype-symbolic.svg"
    DESTINATION "${CMAKE_INSTALL_DATADIR}/icons/hicolor/symbolic/apps")
install(FILES "${MISSTYPE_ROOT}/Resources/MisstypeIcon.svg"
    DESTINATION "${CMAKE_INSTALL_DATADIR}/icons/hicolor/scalable/apps" RENAME misstype.svg)

install(FILES
    "${MISSTYPE_LEXICON_DIR}/lexicon.tsv"
    "${MISSTYPE_LEXICON_DIR}/toneless.tsv"
    "${MISSTYPE_ROOT}/Resources/local_phrases.tsv"
    DESTINATION "${CMAKE_INSTALL_DATADIR}/misstype")
# Optional English word list (mixed typing); absent = feature off. CC BY-SA, see THIRD_PARTY_NOTICES.md.
# Optional homophone word-bigram table (experimental, CC0 data, see
# third_party/HPLT/LICENSE.md); absent or malformed = decoding is unchanged.
if(EXISTS "${MISSTYPE_ROOT}/Resources/homophone.bin")
    install(FILES "${MISSTYPE_ROOT}/Resources/homophone.bin" DESTINATION "${CMAKE_INSTALL_DATADIR}/misstype")
endif()
# Word-pair model and the place names it was trained with (CC0 / Taiwan open
# data, see third_party/HPLT and third_party/TaiwanOpenData); the core loads
# place_names.tsv only together with the model. Absent = decoding as before.
# The model is a Git LFS file: a checkout without `git lfs pull` holds a
# pointer, left out here like an absent model (packaging scripts refuse it,
# script/require_lfs.sh).
set(_misstype_model "${MISSTYPE_ROOT}/Resources/word_model.bin")
if(EXISTS "${_misstype_model}")
    file(READ "${_misstype_model}" _misstype_model_head LIMIT 40)
    if(_misstype_model_head MATCHES "^version https://git-lfs")
        message(WARNING "Resources/word_model.bin is a Git LFS pointer (run 'git lfs pull'); installing without the word model")
    else()
        install(FILES "${_misstype_model}" "${MISSTYPE_ROOT}/Resources/place_names.tsv" DESTINATION "${CMAKE_INSTALL_DATADIR}/misstype")
    endif()
endif()
if(EXISTS "${MISSTYPE_ROOT}/.cache/frequencywords/english.tsv")
    install(FILES "${MISSTYPE_ROOT}/.cache/frequencywords/english.tsv" DESTINATION "${CMAKE_INSTALL_DATADIR}/misstype")
endif()
install(FILES "${MISSTYPE_ROOT}/LICENSE" "${MISSTYPE_ROOT}/THIRD_PARTY_NOTICES.md" DESTINATION "${CMAKE_INSTALL_DOCDIR}")
install(DIRECTORY "${MISSTYPE_ROOT}/third_party/" DESTINATION "${CMAKE_INSTALL_DOCDIR}/third_party")
# misstypectl (settings + dictionary CLI), which the settings window drives.
if(EXISTS "${MISSTYPE_CAPI_DIR}/misstypectl")
    install(PROGRAMS "${MISSTYPE_CAPI_DIR}/misstypectl" DESTINATION "${CMAKE_INSTALL_BINDIR}")
endif()

# Headless conformance test against a real ibus-daemon (script/linux/test_ibus.sh).
add_executable(test-misstype-ibus test/test_ibus.c)
target_include_directories(test-misstype-ibus PRIVATE ${IBUS_INCLUDE_DIRS})
target_compile_options(test-misstype-ibus PRIVATE -Wall -Wextra)
target_link_libraries(test-misstype-ibus PRIVATE ${IBUS_LIBRARIES})
