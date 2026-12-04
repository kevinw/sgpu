#scope_export

#if RENDER_CAPTURE {

    gpu_capture_start :: () -> Gpu_Result {
        rdoc_api.StartFrameCapture(null, null);
        return .SUCCESS;
    }

    gpu_capture_end :: () {
        if rdoc_api {
            rdoc_api.EndFrameCapture(null, null);
        }
    }

    gpu_scoped_capture :: (caller := #scope_caller) #expand {
        gpu_capture_start();

        defer,scope(caller) gpu_capture_end();
    }

#scope_module

    gpu_capture_init :: () {
        init_renderdoc();
    }

#scope_file

    init_renderdoc :: () {
        #if OS == .LINUX {
            #import "POSIX";

            mod := dlopen("./librenderdoc.so", RTLD_NOW | RTLD_GLOBAL);
            assert(mod != null);
            get_api := cast(pRENDERDOC_GetAPI)dlsym(mod, "RENDERDOC_GetAPI");
        } else {
            #import "Windows";

            mod := GetModuleHandleA("renderdoc.dll");
            assert(mod != null);
            get_api := cast(pRENDERDOC_GetAPI)GetProcAddress(mod, "RENDERDOC_GetAPI");
        }

        ret := get_api(.eRENDERDOC_API_Version_1_6_0, cast(**void)(*rdoc_api));
        assert(ret == 1);
    }

    rdoc_api: *RENDERDOC_API_1_6_0;

    #import,file "modules/renderdoc/module.jai";
} else {
    gpu_capture_start :: () -> Gpu_Result {
        return .SUCCESS;
    }

    gpu_capture_end :: () {
    }

    gpu_scoped_capture :: () #expand {
    }
}
