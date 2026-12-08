/* offset_of$'s oracle: <stddef.h> on the struct the backend emitted for
   tests/offset_of.ty, printed in the fixture's own "T.field <n>" shape.
   Run with --layout, it prints the same structs in the shape
   tests/offset_of.sh diffs against the TIR's struct metadata:
       lay <T> <size> <align>
       off <T> <field> <offset>
   The generated C is included FIRST: it defines the feature macros its own
   includes need, and a header included before it would freeze them out. */
#define main offset_of_program_main
#include TYCHO_OFFSET_OF_GENERATED
#undef main

#define OFF(t, f, label) printf("%s %zu\n", label, offsetof(t, f))
#define SZ(t, label) printf("%s.size %zu\n", label, sizeof(t))

int main(int argc, char **argv) {
    if (argc > 1 && argv[1][0] == '-' && argv[1][2] == 'l') {
        printf("lay Regs %zu %zu\n", sizeof(S_Regs), _Alignof(S_Regs));
        printf("off Regs tag %zu\n", offsetof(S_Regs, f_tag));
        printf("off Regs count %zu\n", offsetof(S_Regs, f_count));
        printf("off Regs kind %zu\n", offsetof(S_Regs, f_kind));
        printf("off Regs stamp %zu\n", offsetof(S_Regs, f_stamp));
        printf("off Regs scale %zu\n", offsetof(S_Regs, f_scale));
        printf("lay Slot %zu %zu\n", sizeof(S_Slot), _Alignof(S_Slot));
        printf("off Slot flag %zu\n", offsetof(S_Slot, f_flag));
        printf("off Slot addr %zu\n", offsetof(S_Slot, f_addr));
        printf("lay Pair %zu %zu\n", sizeof(S_Pair), _Alignof(S_Pair));
        printf("off Pair lo %zu\n", offsetof(S_Pair, f_lo));
        printf("off Pair hi %zu\n", offsetof(S_Pair, f_hi));
        printf("lay Wide %zu %zu\n", sizeof(S_Wide), _Alignof(S_Wide));
        printf("off Wide flag %zu\n", offsetof(S_Wide, f_flag));
        printf("off Wide ratio %zu\n", offsetof(S_Wide, f_ratio));
        printf("off Wide inner %zu\n", offsetof(S_Wide, f_inner));
        printf("off Wide grid %zu\n", offsetof(S_Wide, f_grid));
        printf("off Wide cb %zu\n", offsetof(S_Wide, f_cb));
        printf("off Wide label %zu\n", offsetof(S_Wide, f_label));
        printf("off Wide hd %zu\n", offsetof(S_Wide, f_hd));
        printf("off Wide shade %zu\n", offsetof(S_Wide, f_shade));
        printf("off Wide val %zu\n", offsetof(S_Wide, f_val));
        return 0;
    }
    SZ(S_Regs, "Regs");
    OFF(S_Regs, f_tag, "Regs.tag");
    OFF(S_Regs, f_count, "Regs.count");
    OFF(S_Regs, f_kind, "Regs.kind");
    OFF(S_Regs, f_stamp, "Regs.stamp");
    OFF(S_Regs, f_scale, "Regs.scale");
    SZ(S_Slot, "Slot");
    OFF(S_Slot, f_flag, "Slot.flag");
    OFF(S_Slot, f_addr, "Slot.addr");
    SZ(S_Wide, "Wide");
    OFF(S_Wide, f_flag, "Wide.flag");
    OFF(S_Wide, f_ratio, "Wide.ratio");
    OFF(S_Wide, f_inner, "Wide.inner");
    OFF(S_Wide, f_grid, "Wide.grid");
    OFF(S_Wide, f_cb, "Wide.cb");
    OFF(S_Wide, f_label, "Wide.label");
    OFF(S_Wide, f_hd, "Wide.hd");
    OFF(S_Wide, f_shade, "Wide.shade");
    OFF(S_Wide, f_val, "Wide.val");
    return 0;
}
