cmake_minimum_required(VERSION 3.20)
project(NppEventExec VERSION 1.0.0 LANGUAGES CXX OBJCXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64")
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
endif()

# Host plugin interface + Scintilla (read-only; NO host changes)
set(NPP_MACOS_DIR      "${CMAKE_SOURCE_DIR}/../../notepad-plus-plus-macos")
set(NPP_PLUGIN_INCLUDE "${NPP_MACOS_DIR}/src")
set(SCINTILLA_INCLUDE  "${NPP_MACOS_DIR}/scintilla/include")

add_library(NppEventExec SHARED src/NppEventExec.mm)
target_include_directories(NppEventExec PRIVATE ${NPP_PLUGIN_INCLUDE} ${SCINTILLA_INCLUDE})
target_link_libraries(NppEventExec PRIVATE "-framework Cocoa")
target_compile_options(NppEventExec PRIVATE
    -Wall -Wno-unused-parameter -fvisibility=hidden
    $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)

# ⚠️ The host loads each plugin as plugins/<Folder>/<Folder>.dylib. Our folder
# is "NppEventExec.macos", so the dylib MUST be "NppEventExec.dylib". The
# project/target name already matches, but pin OUTPUT_NAME so it can never drift.
set_target_properties(NppEventExec PROPERTIES PREFIX "" SUFFIX ".dylib" OUTPUT_NAME "NppEventExec")
target_link_options(NppEventExec PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")

# Install (real plugins dir). NppEventExec ships no toolbar icon or bundled
# resources it reads at runtime — the rules CSV lives in the host's plugin
# config dir (NPPM_GETPLUGINSCONFIGDIR), created on first save.
set(PLUGIN_INSTALL_DIR "$ENV{HOME}/Library/Application Support/Nextpad++/plugins/NppEventExec")
install(TARGETS NppEventExec DESTINATION "${PLUGIN_INSTALL_DIR}")
