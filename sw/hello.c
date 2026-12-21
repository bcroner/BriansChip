// Every hart says hello through the UART in turn; hart 0 then passes.
#include "brv.h"
static volatile uint64_t turn;
int main(void) {
    const uint64_t h = CSRR(mhartid);
    while (turn != h) {}
    puts_("hello from hart "); putu(h); puts_("\n");
    turn = h + 1;
    if (h == 0) { while (turn != NUM_HARTS) {} pass(); }
    for (;;) {}
    return 0;
}
