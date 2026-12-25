cmake_minimum_required(VERSION 3.24)
project(wrtssh LANGUAGES C CXX)

# Build for the application's existing minimum SDK rather than requiring the
# API 23, arm64-only OHCrypto port. Never link the build host's libcrypto.
include(FetchContent)
include(ExternalProject)
find_program(PERL perl REQUIRED NO_CMAKE_FIND_ROOT_PATH)
find_program(MAKE make REQUIRED NO_CMAKE_FIND_ROOT_PATH)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
if(OHOS_ARCH STREQUAL "arm64-v8a")
  set(OPENSSL_TARGET linux-aarch64)
elseif(OHOS_ARCH STREQUAL "armeabi-v7a")
  set(OPENSSL_TARGET linux-armv4)
  set(OPENSSL_ARCH_FLAGS -march=armv7a)
elseif(OHOS_ARCH STREQUAL "x86_64")
  set(OPENSSL_TARGET linux-x86_64)
else()
  message(FATAL_ERROR "Unsupported SSH ABI: ${OHOS_ARCH}")
endif()

FetchContent_Declare(openssl_src
  URL https://github.com/openssl/openssl/releases/download/openssl-3.5.10/openssl-3.5.10.tar.gz
  URL_HASH SHA256=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
  TLS_VERIFY TRUE)
FetchContent_MakeAvailable(openssl_src)
set(CRYPTO_DIR "${CMAKE_CURRENT_BINARY_DIR}/crypto")
file(MAKE_DIRECTORY "${CRYPTO_DIR}/include")
ExternalProject_Add(wrt_crypto
  SOURCE_DIR "${openssl_src_SOURCE_DIR}" BINARY_DIR "${CRYPTO_DIR}"
  CONFIGURE_COMMAND ${CMAKE_COMMAND} -E env
    "CC=${CMAKE_C_COMPILER}" "AR=${CMAKE_AR}" "RANLIB=${CMAKE_RANLIB}"
    "CFLAGS=--target=${CMAKE_C_COMPILER_TARGET} --sysroot=${CMAKE_SYSROOT} ${OPENSSL_ARCH_FLAGS} -fPIC -Os -ffunction-sections -fdata-sections -fstack-protector-strong"
    ${PERL} <SOURCE_DIR>/Configure ${OPENSSL_TARGET} no-shared no-asm no-module no-tests no-dso no-engine no-autoload-config
  BUILD_COMMAND ${MAKE} -s -j4 build_generated COMMAND ${MAKE} -s -j4 libcrypto.a
  BUILD_BYPRODUCTS "${CRYPTO_DIR}/libcrypto.a" INSTALL_COMMAND "")

set(BUILD_SHARED_LIBS OFF)
set(BUILD_TESTING OFF)
set(BUILD_EXAMPLES OFF)
set(ENABLE_DEBUG_LOGGING OFF)
set(LIBSSH2_DISABLE_INSTALL ON)
set(LIBSSH2_BUILD_DOCS OFF)
list(PREPEND CMAKE_MODULE_PATH "${CMAKE_CURRENT_SOURCE_DIR}/cmake")
set(CRYPTO_BACKEND OpenSSL CACHE STRING "libssh2 crypto provider" FORCE)
set(HAVE_BORINGSSL FALSE)
FetchContent_Declare(ssh2
  URL https://codeload.github.com/libssh2/libssh2/tar.gz/42e3e67ecf648c2f63ee733171ae4bc743d00af2
  URL_HASH SHA256=469851b29b7b6263fde8974d9cfc0528317e95396e4b7240d60cd656b3463283
  TLS_VERIFY TRUE)
FetchContent_MakeAvailable(ssh2)

add_library(wrtssh SHARED SshBridge.cpp)
target_compile_features(wrtssh PRIVATE cxx_std_17)
target_link_options(wrtssh PRIVATE -Wl,--exclude-libs,ALL -Wl,--gc-sections)
target_link_libraries(wrtssh PRIVATE libace_napi.z.so libssh2_static)
