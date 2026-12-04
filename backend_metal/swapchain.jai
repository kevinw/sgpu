Native_Window_Type :: enum {
    UNKNOWN;
    WIN32;
    X11;
    WAYLAND;
    COCOA;
}

// Push and defer a pop in the parent scope, an autorelease pool for this frame
gpu_push_frame :: (caller := #scope_caller) #expand {
    assert(frame_autorelease_pool == null);
    frame_autorelease_pool = objc_new(NSAutoreleasePool);
    defer,scope(caller) release_and_set_null(*frame_autorelease_pool);
}

gpu_init_swapchain :: (native_window: u64) {
    window_type: Native_Window_Type;
    #if      OS == .WINDOWS then window_type = .WIN32;
    else #if OS == .LINUX   then window_type = .X11;
    else #if OS == .MACOS   then window_type = .COCOA;
    else assert(false, "Unsupported OS");
    gpu_init_swapchain(native_window, window_type);
}

gpu_init_swapchain :: (native_window: u64, window_type: Native_Window_Type) {
    assert(window_type == .COCOA, "Only Cocoa windows are supported on Metal");

    native_window_handle = native_window;
    native_window_type = window_type;

    // Get the CAMetalLayer from the NSWindow
    ns_window := cast(*NSWindow) native_window;
    swapchain_layer = ns_window_get_metal_layer(ns_window);
    assert(swapchain_layer != null, "Failed to get CAMetalLayer from window");

    // Configure the CAMetalLayer
    {
        using swapchain_layer;
        setDevice(swapchain_layer, mtl_device);
        setPixelFormat(swapchain_layer, .BGRA8Unorm);
        setFramebufferOnly(swapchain_layer, YES);
        setMaximumDrawableCount(swapchain_layer, MAX_FRAMES_IN_FLIGHT.(NSUInteger));
        update_metal_layer_drawable_size(ns_window);

        // Get the initial drawable size
        drawable_size := drawableSize(swapchain_layer);

        if drawable_size.width == 0 && drawable_size.height == 0
            log_error("ZERO drawable_size: %", drawable_size);

        surface_width  = cast(u32) drawable_size.width;
        surface_height = cast(u32) drawable_size.height;
    }


    // Create the frame completion event for synchronization
    frame_completion_event = mtl_device.newSharedEvent(mtl_device);
    assert(frame_completion_event != null);
    if frame_completion_event != null {
        // Use 1-based frame completion values:
        // frame N submission signals value N+1 when finished.
        frame_completion_event.setSignaledValue(frame_completion_event, 0);
    }

    ensure_swapchain_layer_residency();
}

gpu_swapchain_resize :: () {
    // Wait for any pending work to complete
    gpu_wait_idle();
    if current_drawable != null {
        release_and_set_null(*current_drawable);
    }
    _current_swapchain_view = 0;
    current_swapchain_view = 0;

    update_metal_layer_drawable_size(xx native_window_handle);

    // Get the new drawable size
    drawable_size := CAMetalLayer.drawableSize(swapchain_layer);
    surface_width  = cast(u32) drawable_size.width;
    surface_height = cast(u32) drawable_size.height;
    cleanup_swapchain_views();
    ensure_swapchain_layer_residency();
}

gpu_destroy_swapchain :: () {
    if current_drawable != null {
        release_and_set_null(*current_drawable);
    }
    cleanup_swapchain_views();
    _current_swapchain_view = 0;
    current_swapchain_view = 0;
    swapchain_layer = null;
}

gpu_set_swapchain_framebuffer_only :: (framebuffer_only: bool) {
    if !swapchain_layer return;
    CAMetalLayer.setFramebufferOnly(swapchain_layer, ifx framebuffer_only then YES else NO);
}

gpu_current_swapchain_view :: () -> Gpu_Texture_View {
    return _current_swapchain_view;
}

gpu_swapchain_acquire :: () -> Gpu_Result, Gpu_Texture_View {
    process_deferred_texture_destroys();

    // Wait if the CPU is trying to submit more than MAX_FRAMES_IN_FLIGHT before the GPU can get to them.
    if frame_index >= MAX_FRAMES_IN_FLIGHT {
        value_to_wait := frame_index - MAX_FRAMES_IN_FLIGHT + 1;
        frame_completion_event.waitUntilSignaledValue(frame_completion_event, value_to_wait, U64_MAX);
    }

    // Get the next drawable from the layer
    current_drawable = CAMetalLayer.nextDrawable(swapchain_layer);
    if current_drawable == null {
        log_error("Failed to get next drawable from CAMetalLayer.");
        sleep_milliseconds(10);
        return .SUCCESS, 0;  // No drawable available (timeout or error)
    }
    retain(current_drawable);

    ensure_swapchain_layer_residency();

    // Get the drawable's texture
    drawable_texture := CAMetalDrawable.texture(current_drawable);
    if drawable_texture == null {
        log_error("Drawable has no texture.");
        release_and_set_null(*current_drawable);
        return .SUCCESS, 0;
    }

    // Create or update the texture view for this drawable
    current_swapchain_view = create_swapchain_texture_view(drawable_texture);
    _current_swapchain_view = current_swapchain_view;

    return .SUCCESS, current_swapchain_view;
}

gpu_submit_swapchain_no_present :: (cmd_buff: Gpu_Command_Buffer, signals: [] Gpu_Timeline_Pair = .[], waits: [] Gpu_Timeline_Pair = .[]) {
    cmd_info := get_cmd_info(cmd_buff);
    if cmd_info == null then return;

    queue := get_queue(cmd_info.queue);
    if queue == null then return;

    // End any active encoder (render or compute)
    end_current_compute_encoder(cmd_info);
    end_current_render_encoder(cmd_info);
    assert(cmd_info.current_render_encoder == null);

    // End the command buffer recording
    cmd_info.cmd_buffer.endCommandBuffer(cmd_info.cmd_buffer);

    last_submit_frame_index = frame_index;
    last_submit_surface_width = surface_width;
    last_submit_surface_height = surface_height;
    last_submit_wait_count = waits.count;
    last_submit_signal_count = signals.count;
    last_submit_had_drawable = current_drawable != null;

    using queue;
    if current_drawable {
        mtl4_queue.waitForDrawable(mtl4_queue, current_drawable);
    }

    for waits {
        semaphore := get_semaphore(it.semaphore);
        if semaphore == null || semaphore.mtl_event == null continue;
        mtl4_queue.waitForEvent(mtl4_queue, semaphore.mtl_event, it.value);
    }

    #if false {

        on_commit_feedback :: (block: *Commit_Feedback_Block, feedback: *MTL4CommitFeedback) #c_call {
            if block == null || block.payload == null return;

            payload := block.payload;
            push_context,defer_pop payload.ctx;
            defer free(payload);
            //defer free(payload.call_site_stack_trace);

            error := feedback.error(feedback);
            if error != null {
                log_error("COMMIT FEEDBACK ERROR: %", nserror_debug_string(error));
                //log_error("  call site stack trace:\n%\n", payload.call_site_stack_trace);
                log_error("  feedback context: frame=% surface=%x% drawable=% waits=% signals=% last_gpu_ms=%", last_submit_frame_index, last_submit_surface_width, last_submit_surface_height, last_submit_had_drawable, last_submit_wait_count, last_submit_signal_count, last_gpu_frame_ms);
                if frame_completion_event != null  {
                    log_error("  events: frame_completion current=% next_target=%", frame_completion_event.signaledValue(frame_completion_event), last_submit_frame_index + 1);
                }
            } else {
                start_time := feedback.GPUStartTime(feedback);
                end_time   := feedback.GPUEndTime(feedback);
                if end_time >= start_time {
                    last_gpu_frame_ms = cast(float) ((end_time - start_time) * 1000.0);
                }
            }
        }

        payload := cast(*Commit_Feedback_Payload) New(Commit_Feedback_Payload);
        assert(payload != null);
        payload.ctx = context;
        payload.ctx.stack_trace = null; // note: This local stack trace will become invalid at the end of this function.

        //stack_trace_str := join(..get_stack_trace_strings(), "\n");
        //payload.call_site_stack_trace = stack_trace_str;

        stack_block := Commit_Feedback_Block.{
            isa = xx _NSConcreteStackBlock,
            invoke = xx on_commit_feedback,
            descriptor = *commit_feedback_block_desc,
            payload = payload,
        };

        heap_block := cast(*Commit_Feedback_Block) Block_copy(*stack_block);
        defer Block_release(heap_block);

        commit_options := objc_scope_new(MTL4CommitOptions);
        commit_options.addFeedbackHandler(commit_options, heap_block);

        mtl4_queue.commit(mtl4_queue, commandBuffers=*cmd_info.cmd_buffer, count=1, options=commit_options);
    } else {
        mtl4_queue.commit(mtl4_queue, commandBuffers=*cmd_info.cmd_buffer, count=1);
    }

    for signals {
        semaphore := get_semaphore(it.semaphore);
        if semaphore == null || semaphore.mtl_event == null continue;
        mtl4_queue.signalEvent(mtl4_queue, semaphore.mtl_event, it.value);
    }

    assert(cmd_info.current_render_encoder == null);
    free_command_buffer(cmd_info);
}

gpu_present_current_swapchain :: (signals: [] Gpu_Timeline_Pair = .[], waits: [] Gpu_Timeline_Pair = .[]) {
    queue := get_queue(gpu_get_queue(.MAIN, 0));
    if queue == null then return;

    using queue;
    for waits {
        semaphore := get_semaphore(it.semaphore);
        if semaphore == null || semaphore.mtl_event == null continue;
        // Present is not part of an MTL4 command buffer commit here, so perform a hard host wait
        // to guarantee the producer queue has reached the requested timeline value.
        semaphore.mtl_event.waitUntilSignaledValue(semaphore.mtl_event, it.value, U64_MAX);
    }

    if current_drawable {
        mtl4_queue.signalDrawable(mtl4_queue, current_drawable);
        current_drawable.present(current_drawable);
        release(current_drawable);
    }

    for signals {
        semaphore := get_semaphore(it.semaphore);
        if semaphore == null || semaphore.mtl_event == null continue;
        mtl4_queue.signalEvent(mtl4_queue, semaphore.mtl_event, it.value);
    }

    // Signal completion for this frame as frame_index + 1 so waits can never target 0.
    mtl4_queue.signalEvent(mtl4_queue, frame_completion_event, frame_index + 1);
    current_drawable = null;
    frame_index += 1;
}

gpu_submit_and_present :: (cmd_buff: Gpu_Command_Buffer, signals: [] Gpu_Timeline_Pair = .[], waits: [] Gpu_Timeline_Pair = .[]) {
    gpu_submit_swapchain_no_present(cmd_buff, waits=waits);
    gpu_present_current_swapchain(signals=signals);
}

gpu_submission_frame_index :: () -> u64 {
    return frame_index;
}

gpu_completed_submission_frame_index :: () -> s64 {
    if frame_completion_event == null return -1;

    completed_value := frame_completion_event.signaledValue(frame_completion_event);
    if completed_value == 0 return -1;
    return cast(s64) completed_value - 1;
}

gpu_last_frame_gpu_ms :: () -> float {
    return last_gpu_frame_ms;
}

#scope_module

Commit_Feedback_Block_Descriptor :: struct {
    reserved: u64;
    size: u64;
}

commit_feedback_block_desc: Commit_Feedback_Block_Descriptor = .{
    size = size_of(Commit_Feedback_Block),
};

Commit_Feedback_Payload :: struct {
    //call_site_stack_trace: string;
    ctx: #Context;
}

Commit_Feedback_Block :: struct {
    isa: *void;
    flags: s32;
    reserved: s32;
    invoke: (*Commit_Feedback_Block, *MTL4CommitFeedback) -> () #c_call;
    descriptor: *Commit_Feedback_Block_Descriptor;
    payload: *Commit_Feedback_Payload;
}

native_window_handle: u64;
native_window_type: Native_Window_Type;
swapchain_layer: *CAMetalLayer;
surface_width: u32;
surface_height: u32;

current_drawable: *CAMetalDrawable;
current_swapchain_view: Gpu_Texture_View;
layer_residency_set: *MTLResidencySet;

frame_completion_event: *MTLSharedEvent;
frame_index: u64 = 0;
last_gpu_frame_ms: float = -1;
last_submit_frame_index: u64;
last_submit_surface_width: u32;
last_submit_surface_height: u32;
last_submit_wait_count: s64;
last_submit_signal_count: s64;
last_submit_had_drawable := false;

// Swapchain texture tracking
Swapchain_Texture_Entry :: struct {
    texture_handle: Gpu_Texture;
    view_handle: Gpu_Texture_View;
    mtl_texture: *MTLTexture;
}

swapchain_textures: [..] Swapchain_Texture_Entry;

swapchain_libSystem :: #library,system "libSystem";

Block_copy :: (block: *void) -> *void #foreign swapchain_libSystem "_Block_copy";
Block_release :: (block: *void) #foreign swapchain_libSystem "_Block_release";
c_malloc :: (size: s64) -> *void #foreign swapchain_libSystem "malloc";
c_free :: (ptr: *void) #foreign swapchain_libSystem "free";

create_swapchain_texture_view :: (mtl_texture: *MTLTexture) -> Gpu_Texture_View {
    // Check if we already have a view for this texture
    for * swapchain_textures {
        if it.mtl_texture == mtl_texture {
            _current_swapchain_view = it.view_handle;
            return it.view_handle;
        }
    }

    // Create new texture and view handles
    width := MTLTexture.width(mtl_texture).(u32);
    height := MTLTexture.height(mtl_texture).(u32);

    texture_desc := Gpu_Texture_Desc.{
        type = ._2D,
        dimensions = .[width, height, 1],
        mip_count = 1,
        layer_count = 1,
        sample_count = 1,
        format = .B8G8R8A8_UNORM,
        usage = .COLOR_ATTACHMENT | .TRANSFER_DST,
    };

    // Add to textures pool
    texture_handle := pool_add(*live_textures, .{
        desc = texture_desc,
        mtl_texture = mtl_texture,
    });
    if texture_handle == 0 {
        log_error("create_swapchain_texture_view: live_textures pool exhausted (MAX_IMAGES=%)", MAX_IMAGES);
        return 0;
    }

    // Create texture view
    view_handle := pool_add(*live_texture_views, .{
        texture = texture_handle,
        mtl_texture = mtl_texture,
        desc = .{
            format = .B8G8R8A8_UNORM,
            base_mip = 0,
            mip_count = 1,
            base_layer = 0,
            layer_count = 1,
        },
    });
    if view_handle == 0 {
        log_error("create_swapchain_texture_view: live_texture_views pool exhausted");
        pool_remove(*live_textures, texture_handle);
        return 0;
    }

    texture := pool_get(live_textures, texture_handle);
    if texture != null {
        texture.default_view = view_handle;
    }

    // Track this swapchain texture
    entry: Swapchain_Texture_Entry;
    entry.texture_handle = texture_handle;
    entry.view_handle = view_handle;
    entry.mtl_texture = mtl_texture;
    array_add(*swapchain_textures, entry);

    _current_swapchain_view = view_handle;

    return view_handle;
}

_current_swapchain_view: Gpu_Texture_View;


cleanup_swapchain_views :: () {
    for swapchain_textures {
        release_texture_view_handle(it.view_handle);
        pool_remove(*live_textures, it.texture_handle);
    }
    array_reset(*swapchain_textures);
    current_swapchain_view = NULL_HANDLE;
    _current_swapchain_view = 0;
}

ns_window_get_metal_layer :: (window: *NSWindow) -> *CAMetalLayer {
    content_view := NSWindow.contentView(window);
    if !content_view {
        log_error("window has no contentView");
        return null;
    }

    // log("Window's contentView: %", content_view);
    // log("Window's contentView hierarchy:\n%", subtree_description(content_view));

    layer := NSView.layer(content_view);
    if !layer {
        log_error("window's contentView has no layer");
        return null;
    }

    // log("Layer of contentView: %", layer);

    // Check if the layer is a CAMetalLayer
    if !is_kind_of_class(cast(id) layer, objc_getClass("CAMetalLayer")) {
        log_error("window's contentView's layer is not a CAMetalLayer, but a %", to_string(class_getName(object_getClass(cast(id) layer))));
        return null;
    }

    return cast(*CAMetalLayer) layer;
}

is_kind_of_class :: (obj: id, class: Class) -> bool {
    sel := sel_registerName("isKindOfClass:");
    func: (id, Selector, Class) -> BOOL #c_call;
    func = xx objc_msgSend;
    return func(obj, sel, class) == YES;
}

subtree_description :: (ns_view: *NSView) -> string {
    sel := sel_registerName("_subtreeDescription");
    func: (*NSView, Selector) -> *NSString #c_call;
    func = xx objc_msgSend;
    str := func(ns_view, sel);
    return to_string(str);
}

shutdown_swapchain :: () {
    layer_residency_set = null;
    release_and_set_null(*frame_completion_event);
}

update_metal_layer_drawable_size :: (window: *NSWindow) {
    content_view := NSWindow.contentView(window);
    if !content_view return;

    bounds := NSView.bounds(content_view);
    r := NSView.convertRectToBacking(content_view, bounds);
    layer := ns_window_get_metal_layer(window);
    if !layer return;
    layer.setDrawableSize(layer, r.size);
}

ensure_swapchain_layer_residency :: () {
    if swapchain_layer == null return;

    queue := get_queue(gpu_get_queue(.MAIN, 0));
    if queue == null || queue.mtl4_queue == null return;

    next_residency_set := swapchain_layer.residencySet(swapchain_layer);
    assert(next_residency_set != null);
    if next_residency_set == null return;

    if next_residency_set == layer_residency_set return;

    if layer_residency_set != null {
        queue.mtl4_queue.removeResidencySet(queue.mtl4_queue, layer_residency_set);
    }

    //
    // TODO: investigate this
    //

    queue.mtl4_queue.addResidencySet(queue.mtl4_queue, next_residency_set);
    layer_residency_set = next_residency_set;
}


frame_autorelease_pool: *NSAutoreleasePool;

#import "Objective_C";
#import "Objective_C/AppKit";
