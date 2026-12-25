# FindOpenSSL normally requires the library to exist at configure time.
# This cross-compiled archive is produced later, by the wrt_crypto target.
add_library(OpenSSL::Crypto STATIC IMPORTED)
add_dependencies(OpenSSL::Crypto wrt_crypto)
set_target_properties(OpenSSL::Crypto PROPERTIES
  IMPORTED_LOCATION "${CRYPTO_DIR}/libcrypto.a"
  INTERFACE_INCLUDE_DIRECTORIES "${CRYPTO_DIR}/include;${openssl_src_SOURCE_DIR}/include")
set(OPENSSL_FOUND TRUE)
set(OpenSSL_FOUND TRUE)
