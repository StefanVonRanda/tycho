/* offset_of$'s oracle: <stddef.h> on the struct the backend emitted for
   tests/offset_of.ty, printed in the fixture's own "T.field <n>" shape.
   The generated C is included FIRST: it defines the feature macros its own
   includes need, and a header included before it would freeze them out. */
#define main offset_of_program_main
#include TYCHO_OFFSET_OF_GENERATED
#undef main

#define OFF(t, f, label) printf("%s %zu\n", label, offsetof(t, f))

int main(void) {
    OFF(S_Regs, f_tag, "Regs.tag");
    OFF(S_Regs, f_count, "Regs.count");
    OFF(S_Regs, f_kind, "Regs.kind");
    OFF(S_Regs, f_stamp, "Regs.stamp");
    OFF(S_Regs, f_scale, "Regs.scale");
    OFF(S_Slot, f_flag, "Slot.flag");
    OFF(S_Slot, f_addr, "Slot.addr");
    return 0;
}
