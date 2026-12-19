// TEST ONLY: exact TLS declarations verified against pinned ios_system 3.0.5
// Headers/ios_system.h (Nicolas Holzschuch, Copyright 2017; BSD-3-Clause).
// Avoid that header's UIKit umbrella in the deliberately partial SDK checkout.
// Never add Tests/Support to production header search paths.
#import <stdio.h>
extern __thread FILE* thread_stdin;
extern __thread FILE* thread_stdout;
extern __thread FILE* thread_stderr;
