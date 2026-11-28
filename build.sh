#!/usr/bin/env bash

# TODO: https://emscripten.org/docs/porting/Debugging.html
set -xeu

PHP_VERSION=8.5.13
PHP_PATH=php-$PHP_VERSION
AST_PATH=ast-1.1.3
TAINT_CHECK_PATH=phan-taint-check-plugin
# Use a standalone version of ace to prevent noise with CSP etc.
ACE_VERSION=1.36.2
ACE_PATH=ace-builds

if ! type emconfigure 2>/dev/null >/dev/null ; then
    echo "emconfigure not found. Install emconfigure and add it to your path (e.g. source emsdk/emsdk_env.sh)"
    exit 1
fi

echo "Check PHP source"
if [ ! -d $PHP_PATH ]; then
    if [ ! -e $PHP_PATH.tar.xz ]; then
        echo "Get PHP source"
        wget https://www.php.net/distributions/$PHP_PATH.tar.xz
    fi
    echo "Extract PHP source"
    tar xf $PHP_PATH.tar.xz
fi

# Patch main/main.c so that display_errors=stderr writes to stderr for every
# SAPI, not only cli/cgi/phpdbg. The embed SAPI used by pib_eval.c relies on it.
# Only this one condition is changed; the rest of main.c stays as upstream.
patch_main_c() {
    local main_c=$PHP_PATH/main/main.c
    local marker="Phan Demo patch: write errors to stderr regardless of SAPI"
    local pattern='^\(\s*\)if ((!strcmp(sapi_module.name, "cli") || !strcmp(sapi_module.name, "cgi") || !strcmp(sapi_module.name, "phpdbg")) &&$'

    if grep -q "$marker" "$main_c"; then
        echo "main.c already patched"
        return 0
    fi
    local matches
    matches=$(grep -c "$pattern" "$main_c" || true)
    if [ "$matches" != "1" ]; then
        echo "Error: expected exactly 1 line to patch in $main_c, found $matches" >&2
        echo "Upstream main.c changed; update patch_main_c in build.sh" >&2
        exit 1
    fi
    sed -i "s#$pattern#\1/* $marker */\n\1if (#" "$main_c"
    grep -q "$marker" "$main_c" || { echo "Error: patching $main_c failed" >&2; exit 1; }
    echo "Patched $main_c"
}

echo "Apply error handler patch"
patch_main_c

echo "Check ast"
if [ ! -d "$PHP_PATH/ext/ast"  ]; then
    if [ ! -f "$AST_PATH.tgz" ]; then
        echo "Get ast"
        wget https://pecl.php.net/get/$AST_PATH.tgz -O $AST_PATH.tgz
    fi
    tar zxf $AST_PATH.tgz
    mv "$AST_PATH" "$PHP_PATH/ext/ast"
fi

echo "Verify taint-check"
if [ ! -e $TAINT_CHECK_PATH ]; then
    echo "Please install phan-taint-check to $TAINT_CHECK_PATH"
    exit 1
fi

echo "Generating taint-check phar"
cd $TAINT_CHECK_PATH

./internal/make_phar.sh
# Check that the phar is not corrupt
php ./build/taint-check.phar --version || exit 1

cd ..
cp $TAINT_CHECK_PATH/build/taint-check.phar $PHP_PATH/

echo "Verify ace editor"
if [ ! -e $ACE_PATH ]; then
    echo "Pull ace editor"
    wget https://github.com/ajaxorg/ace-builds/archive/v$ACE_VERSION.tar.gz -O $ACE_PATH.tar.gz
    tar zxf $ACE_PATH.tar.gz
    # Make it version-agnostic
    mv ace-builds-$ACE_VERSION ace-builds
fi

echo "Configure"

# https://emscripten.org/docs/porting/Debugging.html
# -g4 can be used to generate source maps for debugging C crashes
# NOTE: If -g4 is used, then firefox can require a lot of memory to load the resulting file.
export CFLAGS='-O3 -DZEND_MM_ERROR=0'
cd $PHP_PATH

# TODO Can we avoid rebuilding if already done?

# Configure this with a minimal set of extensions, statically compiling the third-party ast library.
# Run buildconf so that ast will a valid configure option
./buildconf --force

set +e
emconfigure ./configure \
  --disable-all \
  --disable-cgi \
  --disable-cli \
  --disable-rpath \
  --disable-phpdbg \
  --with-valgrind=no \
  --without-pear \
  --without-valgrind \
  --without-pcre-jit \
  --with-layout=GNU \
  --enable-ast \
  --enable-bcmath \
  --enable-ctype \
  --enable-embed=static \
  --enable-filter \
  --enable-json \
  --enable-phar \
  --enable-mbstring \
  --disable-mbregex \
  --disable-fiber-asm \
  --enable-tokenizer \
  --disable-opcache-jit

if [ $? -ne 0 ]; then
    echo "emconfigure failed. Content of config.log:"
    cat config.log
    exit 1
fi

set -e

echo "Build"

emmake make clean
# Debug failures with export EMCC_DEBUG=1; emmake make -j5 VERBOSE=1
emmake make -j5

rm -rf out
mkdir -p out

# Package taint-check separately since the PHP license is incompatible with GPL
sh $EMSDK/upstream/emscripten/tools/file_packager out/php.data --preload taint-check.phar --js-output=out/taint-check.js

emcc $CFLAGS -I . -I Zend -I main -I TSRM/ ../pib_eval.c -c -o pib_eval.o
# NOTE: If this crashes with code 16, ASSERTIONS=1 is useful
# -s IMPORTED_MEMORY=1 may help reduce memory if emscripten 3.0.10 is used?
# XXX No "PHP" export name because of https://github.com/emscripten-core/emscripten/issues/22757
emcc $CFLAGS \
  -s ENVIRONMENT=web \
  -s EXPORTED_FUNCTIONS='["_pib_eval", "_pib_force_exit", "_php_embed_init", "_zend_eval_string", "_php_embed_shutdown"]' \
  -s EXPORTED_RUNTIME_METHODS='["ccall","FS","UTF8ToString","lengthBytesUTF8","stringToUTF8","getValue","setValue","ENV"]' \
  -s MODULARIZE=1 \
  -s INITIAL_MEMORY=134217728 \
  -s ALLOW_MEMORY_GROWTH=1 \
  -s MAXIMUM_MEMORY=2147483648 \
  -s STACK_SIZE=33554432 \
  -s ASSERTIONS=0 \
  -s INVOKE_RUN=0 \
  -s FORCE_FILESYSTEM=1 \
  -s ERROR_ON_UNDEFINED_SYMBOLS=0 \
  -s INCOMING_MODULE_JS_API='["print","printErr","onAbort","wasmBinary","getPreloadedPackage"]' \
  --pre-js out/taint-check.js \
  libs/libphp.a pib_eval.o -o out/php.js

cp out/php.wasm out/php.js out/php.data ..

cd ..

mkdir -p html
cp -r index.html php.{js,wasm,data} static $ACE_PATH html/

echo "Done"
