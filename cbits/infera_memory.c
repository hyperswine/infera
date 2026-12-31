#include "Rts.h"
#include <unistd.h>
#include <stdio.h>
#include <time.h>

/* Bound the Haskell heap by the machine rather than by a constant: unless
   GHCRTS=-M chose a limit, allow three quarters of physical memory. Running
   past it raises HeapOverflow, which the CLI, REPL and run mode report as
   an out-of-memory fault instead of letting the system kill the process. */
/* infera --memory SIZE: an explicit limit in bytes. */
void infera_set_heap_limit(unsigned long long bytes) {
    unsigned long long blocks = bytes / BLOCK_SIZE;
    if (blocks == 0) blocks = 1;
    RtsFlags.GcFlags.maxHeapSize = blocks > 0xffffffffULL ? 0xffffffffU : (uint32_t)blocks;
}

void infera_cap_heap(void) {
    if (RtsFlags.GcFlags.maxHeapSize != 0) return;
    long pages = sysconf(_SC_PHYS_PAGES), size = sysconf(_SC_PAGESIZE);
    if (pages <= 0 || size <= 0) return;
    unsigned long long bytes = (unsigned long long)pages * (unsigned long long)size / 4 * 3;
    unsigned long long blocks = bytes / BLOCK_SIZE;
    RtsFlags.GcFlags.maxHeapSize = blocks > 0xffffffffULL ? 0xffffffffU : (uint32_t)blocks;
}

/* Whether the Haskell heap could grow by this much and still take no more than
   a quarter of its limit. */
int infera_heap_has_room(unsigned long long bytes) {
    unsigned long long limit = (unsigned long long)RtsFlags.GcFlags.maxHeapSize * BLOCK_SIZE;
    return limit == 0 || (unsigned long long)mblocks_allocated * MBLOCK_SIZE + bytes <= limit / 4;
}

/* How many bytes may be live after a major collection, or 0 if there is no
   limit. If it is more, the RTS raises HeapOverflow: it wants to have room for
   a copy of the oldest generation, and for what is allocated between two
   collections (resize_generations in rts/sm/GC.c). So it is about half of the
   heap limit. */
unsigned long long infera_heap_usable(void) {
    unsigned long long limit = RtsFlags.GcFlags.maxHeapSize;
    unsigned long long spare = (unsigned long long)(RtsFlags.GcFlags.pcFreeHeap * limit / 200);
    unsigned long long nurseries = (unsigned long long)RtsFlags.GcFlags.minAllocAreaSize * getNumCapabilities();
    if (nurseries > spare) spare = nurseries;
    if (limit == 0) return 0;
    return limit > spare ? (limit - spare) / 2 * BLOCK_SIZE : 1;
}

/* A generation is larger to the threaded RTS than to code that is compiled
   without -threaded, as this is, so `generations[1]` is not the second one
   here. They have to be followed from one to the next. */

/* How many bytes are in use, or were at the last collection and have not been
   found to be free since. */
unsigned long long infera_heap_used(void) {
    unsigned long long blocks = 0;
    for (generation *g = g0; ; g = g->to) {
        blocks += g->n_blocks + g->n_large_blocks + g->n_compact_blocks;
        if (g == oldest_gen) return blocks * BLOCK_SIZE;
    }
}

/* How many garbage collections there have been. */
unsigned long long infera_collections(void) {
    unsigned long long all = 0;
    for (generation *g = g0; ; g = g->to) {
        all += g->collections;
        if (g == oldest_gen) return all;
    }
}

/* The processor time that the calling thread has used, in nanoseconds. */
unsigned long long infera_thread_time(void) {
    struct timespec used;
    if (clock_gettime(CLOCK_THREAD_CPUTIME_ID, &used) != 0) return 0;
    return (unsigned long long)used.tv_sec * 1000000000ULL + (unsigned long long)used.tv_nsec;
}

/* The RTS calls this when the heap limit is reached where no exception can
   be raised. It replaces the RTS message, which suggests +RTS -M (the infera
   command does not read +RTS), and exits with 2: no result. */
void OutOfHeapHook(W_ request_size, W_ heap_size) {
    (void)request_size;
    /* The same opening words as outOfMemoryMessage in Infera.Error, so the
       stop reads alike whether the RTS or the engine notices it first. */
    fprintf(stderr, "Error: I ran out of memory: the heap limit of %llu MiB was reached "
                    "(three quarters of physical memory, or `--memory`).\n",
            (unsigned long long)heap_size / (1024 * 1024));
    fflush(stderr);
    _exit(2);
}
