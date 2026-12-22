// Part of core/host/m32run.cpp: main's probe --ffenable.
        if (do_ffenable) {
            hdr("what ES 1.1's state queries say of the client arrays");
            // An engine saves the fixed-function state it is about to
            // disturb -- glIsEnabled or glGetBooleanv of each client array,
            // the size, type, stride and pointer each was described with --
            // and puts back what it read. What it reads is answered by
            // es1Enabled and es1ArrayQuery from the state the bridge keeps,
            // and those are asked here with the state a guest would have
            // left: the vertex array and unit zero's coordinates on, the
            // colour array off, unit one's coordinates on a buffer and off.
            // No GL context is needed, which is why these are functions of
            // the state and nothing else.
            Es1Switches s;
            s.array_on[0] = true;   // GL_VERTEX_ARRAY
            s.array_on[1] = true;   // GL_TEXTURE_COORD_ARRAY, unit zero
            s.array_on[5] = true;   // GL_NORMAL_ARRAY
            s.texture_2d[0] = true;
            s.alpha_test = true;
            s.light[3] = true;
            s.clip[5] = true;
            Es1Array arrays[8];
            arrays[0] = {0x00123450u, 20, 3, 0x1406 /* GL_FLOAT */, 0, true};
            arrays[1] = {0x0012345Cu, 20, 2, 0x1402 /* GL_SHORT */, 0, true};
            arrays[6] = {12u, 16, 2, 0x140C /* GL_FIXED */, 7, true};
            auto on = [&](const char* what, unsigned cap) {
                printf("  %-52s %d\n", what, es1Enabled(s, cap));
            };
            auto value = [&](const char* what, unsigned pname) {
                uint32_t v = 0xDEADu;
                const bool known = es1ArrayQuery(arrays, s.client_unit, pname, &v);
                if (known) printf("  %-52s %#x\n", what, v);
                else printf("  %-52s not an array's\n", what);
            };
            on("GL_VERTEX_ARRAY (1)", 0x8074);
            on("GL_NORMAL_ARRAY (1)", 0x8075);
            on("GL_COLOR_ARRAY (0)", 0x8076);
            on("GL_TEXTURE_COORD_ARRAY, client unit 0 (1)", 0x8078);
            on("GL_TEXTURE_2D, unit 0 (1)", 0x0DE1);
            on("GL_ALPHA_TEST (1)", 0x0BC0);
            on("GL_LIGHTING (0)", 0x0B50);
            on("GL_LIGHT3 (1)", 0x4003);
            on("GL_LIGHT2 (0)", 0x4002);
            on("GL_CLIP_PLANE5 (1)", 0x3005);
            on("GL_POINT_SIZE_ARRAY_OES (0)", 0x8B9C);
            // The nine ES 2.0 kept, and a name that is no switch: not this
            // function's to answer.
            on("GL_BLEND (-1)", 0x0BE2);
            on("GL_DEPTH_TEST (-1)", 0x0B71);
            on("GL_VIEWPORT (-1)", 0x0BA2);
            value("GL_VERTEX_ARRAY_SIZE (3)", 0x807A);
            value("GL_VERTEX_ARRAY_TYPE (0x1406)", 0x807B);
            value("GL_VERTEX_ARRAY_STRIDE (0x14)", 0x807C);
            value("GL_VERTEX_ARRAY_POINTER (0x123450)", 0x808E);
            value("GL_TEXTURE_COORD_ARRAY_SIZE, unit 0 (2)", 0x8088);
            value("GL_TEXTURE_COORD_ARRAY_TYPE, unit 0 (0x1402)", 0x8089);
            value("GL_TEXTURE_COORD_ARRAY_POINTER, unit 0", 0x8092);
            // Never described: ES 1.1's initial values.
            value("GL_COLOR_ARRAY_SIZE, never set (4)", 0x8081);
            value("GL_COLOR_ARRAY_TYPE, never set (0x1406)", 0x8082);
            value("GL_COLOR_ARRAY_POINTER, never set (0)", 0x8090);
            value("GL_NORMAL_ARRAY_TYPE, never set (0x1406)", 0x807E);
            value("GL_VIEWPORT", 0x0BA2);
            // The other unit's array is another array.
            s.client_unit = 1;
            s.active_unit = 1;
            on("GL_TEXTURE_COORD_ARRAY, client unit 1 (0)", 0x8078);
            on("GL_TEXTURE_2D, unit 1 (0)", 0x0DE1);
            on("GL_VERTEX_ARRAY, client unit 1 (1)", 0x8074);
            value("GL_TEXTURE_COORD_ARRAY_TYPE, unit 1 (0x140c)", 0x8089);
            value("GL_TEXTURE_COORD_ARRAY_STRIDE, unit 1 (0x10)", 0x808A);
            value("GL_TEXTURE_COORD_ARRAY_BUFFER_BINDING, unit 1", 0x889A);
            value("GL_TEXTURE_COORD_ARRAY_POINTER, unit 1 (0xc)", 0x8092);
            s.array_on[6] = true;
            on("...and switched on (1)", 0x8078);
            // A unit past the two modelled has no array.
            s.client_unit = 2;
            on("GL_TEXTURE_COORD_ARRAY, client unit 5 (0)", 0x8078);
            value("GL_TEXTURE_COORD_ARRAY_SIZE, unit 5 (4)", 0x8088);
            // The bracket itself: save, disturb, restore.
            s.client_unit = 0;
            const int saved[4] = {es1Enabled(s, 0x8074), es1Enabled(s, 0x8075),
                                  es1Enabled(s, 0x8076), es1Enabled(s, 0x8078)};
            const bool before[4] = {s.array_on[0], s.array_on[5], s.array_on[2], s.array_on[1]};
            s.array_on[0] = s.array_on[5] = s.array_on[2] = s.array_on[1] = false;
            s.array_on[0] = saved[0] == 1;
            s.array_on[5] = saved[1] == 1;
            s.array_on[2] = saved[2] == 1;
            s.array_on[1] = saved[3] == 1;
            const bool same = s.array_on[0] == before[0] && s.array_on[5] == before[1] &&
                              s.array_on[2] == before[2] && s.array_on[1] == before[3];
            printf("  %-52s %d\n", "a save and a restore leave the arrays (1)", same ? 1 : 0);
            return 0;
        }
