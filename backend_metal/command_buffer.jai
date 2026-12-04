
gpu_get_queue :: (queue_type: Gpu_Queue_Type, queue_index: u32) -> Gpu_Queue {
    for queues {
        if it.type == queue_type && it.index_in_type == queue_index {
            return (it_index + 1).(Gpu_Queue);
        }
    }

    return 0;
}

gpu_start_command_recording :: (queue_handle: Gpu_Queue) -> Gpu_Result, Gpu_Command_Buffer {
    queue := get_queue(queue_handle);
    if queue == null return_error(.FATAL_ERROR_UNKNOWN, 0, "gpu_start_command_recording: invalid queue handle %", queue_handle);

    allocator_index := frame_index % MAX_FRAMES_IN_FLIGHT;
    allocator := queue.command_allocators[allocator_index];
    assert(allocator != null);
    if queue.command_allocator_reset_frame[allocator_index] != frame_index {
        allocator.reset(allocator);
        queue.command_allocator_reset_frame[allocator_index] = frame_index;
    }

    cmd_buffer := queue.command_buffers[allocator_index];
    if cmd_buffer == null {
        log_error("Failed to get persistent command buffer for queue=% slot=%", queue_handle, allocator_index);
        return_error(.ERROR_COMMAND_BUFFER_LIMIT_EXCEEDED, 0, "gpu_start_command_recording: persistent command buffer missing");
    }

    // Begin the command buffer with the allocator
    cmd_buffer.beginCommandBufferWithAllocator(cmd_buffer, allocator);

    // Store the command buffer info
    cmd_info: Command_Buffer_Info = { cmd_buffer = cmd_buffer, queue = queue_handle };

    // Find an empty slot in live command buffers
    found_slot := false;
    slot_index: s64 = -1;
    for * live_command_buffers {
        if it.cmd_buffer == null {
            assert(it.current_compute_encoder == null && it.current_render_encoder == null);
            it.* = cmd_info;
            slot_index = it_index;
            found_slot = true;
            break;
        }
    }

    if !found_slot {
        slot_index = live_command_buffers.count;
        array_add(*live_command_buffers, cmd_info);
    }

    cmd_buff_handle := cast(Gpu_Command_Buffer) (slot_index + 1);

    return .SUCCESS, cmd_buff_handle;
}

gpu_get_native_command_buffer :: (cmd: Gpu_Command_Buffer) -> *MTL4CommandBuffer {
    cmd_info := get_cmd_info(cmd);
    return ifx cmd_info.cmd_buffer;
}

gpu_get_native_render_encoder :: (cmd: Gpu_Command_Buffer) -> *MTL4RenderCommandEncoder {
    cmd_info := get_cmd_info(cmd);
    return ifx cmd_info.current_render_encoder;
}

gpu_end_native_encoders :: (cmd: Gpu_Command_Buffer) {
    cmd_info := get_cmd_info(cmd);
    if cmd_info == null then return;

    end_current_compute_encoder(cmd_info);
    end_current_render_encoder(cmd_info);
}

gpu_memcpy :: (cmd: Gpu_Command_Buffer, dest: Gpu_Ptr, src: Gpu_Ptr, num_bytes: s64) -> Gpu_Result {
    cmd_info := get_cmd_info(cmd);
    if cmd_info == null return .ERROR_INVALID_BUFFER;

    dest_result, dest_buffer, dest_offset := get_buffer_and_offset(dest);
    if dest_result != .SUCCESS return dest_result;

    src_result, src_buffer, src_offset := get_buffer_and_offset(src);
    if src_result != .SUCCESS return src_result;

    // End any render encoder before starting compute/blit
    end_current_render_encoder(cmd_info);

    // Get or create the MTL4 compute encoder (handles blit operations in Metal 4)
    compute_encoder := ensure_compute_encoder(cmd_info);
    if compute_encoder == null return .FATAL_ERROR_UNKNOWN;

    // Perform the copy using MTL4ComputeCommandEncoder
    MTL4ComputeCommandEncoder.copyFromBuffer(
        compute_encoder,
        src_buffer,
        src_offset.(NSUInteger),
        dest_buffer,
        dest_offset.(NSUInteger),
        num_bytes.(NSUInteger)
    );

    return .SUCCESS;
}

gpu_barrier :: (cmd: Gpu_Command_Buffer, src_stage: Stage, dst_stage: Stage) {
    using cmd_info := get_cmd_info(cmd);
    if cmd_info == null then return;

    src_mtl_stage := stage_to_mtl_stages(src_stage);
    dst_mtl_stage := stage_to_mtl_stages(dst_stage);

    if src_stage == .COMPUTE_SHADER && dst_stage == .COMPUTE_SHADER && current_compute_encoder != null {
        fence := MTLDevice.newFence(mtl_device);
        if fence != null {
            MTL4CommandEncoder.updateFence(
                cast(*MTL4CommandEncoder) current_compute_encoder,
                fence,
                src_mtl_stage
            );
            end_current_compute_encoder(cmd_info);

            next_compute_encoder := ensure_compute_encoder(cmd_info);
            if next_compute_encoder != null {
                MTL4CommandEncoder.waitForFence(
                    cast(*MTL4CommandEncoder) next_compute_encoder,
                    fence,
                    dst_mtl_stage
                );
            }
            release(fence);
            return;
        }
    }

    if current_compute_encoder != null {
        MTL4CommandEncoder.barrierAfterStages(
            current_compute_encoder,
            src_mtl_stage,
            dst_mtl_stage,
            cast(MTL4VisibilityOptions) MTL4VisibilityOption.Device
        );
    }
    if current_render_encoder != null {
        MTL4CommandEncoder.barrierAfterStages(
            current_render_encoder,
            src_mtl_stage,
            dst_mtl_stage,
            cast(MTL4VisibilityOptions) MTL4VisibilityOption.Device
        );
    }
    if current_compute_encoder == null && current_render_encoder == null {
        log_error("gpu_barrier: no active encoder; barrier % -> % has no Metal4 encoder to encode into", src_stage, dst_stage);
    }

    if current_compute_encoder != null  end_current_compute_encoder(cmd_info);
    if current_render_encoder != null   end_current_render_encoder(cmd_info);
}

gpu_buffer_barrier :: (cmd: Gpu_Command_Buffer, buffer: Gpu_Ptr, src_stage: Stage, src_access: Gpu_Access, dst_stage: Stage, dst_access: Gpu_Access) -> Gpu_Result {
    cmd_info := get_cmd_info(cmd);
    if cmd_info == null return .ERROR_INVALID_BUFFER;
    if buffer == 0 return .ERROR_INVALID_BUFFER;

    // Metal4 doesn't expose Vulkan-style access masks for raw-address buffers. For the
    // specific compute-write -> indirect-read hazard, use a conservative queue completion
    // boundary for correctness. We can refine this later if we find a lighter-weight
    // queue/event mechanism that proves sufficient.
    if (src_access & .SHADER_WRITE) != 0 && (dst_access & .INDIRECT_READ) != 0 {
        end_current_compute_encoder(cmd_info);
        end_current_render_encoder(cmd_info);
        gpu_queue_wait_idle(cmd_info.queue);
        return .SUCCESS;
    }

    gpu_barrier(cmd, src_stage, dst_stage);
    return .SUCCESS;
}

gpu_render_pass_transition :: (cmd: Gpu_Command_Buffer, before: Pass_Access, after: Pass_Access) {
    using cmd_info := get_cmd_info(cmd);
    if cmd_info == null then return;

    access_to_mtl_stages :: (access: Pass_Access) -> MTLStages {
        if access == .NONE return cast(MTLStages) 0;
        if access == .COLOR_ATTACHMENT_WRITE return cast(MTLStages) MTLStage.Fragment;
        if access == .DEPTH_STENCIL_ATTACHMENT_WRITE return cast(MTLStages) MTLStage.Fragment;
        if access == .SHADER_READ return cast(MTLStages)(MTLStage.Vertex | .Fragment | .Dispatch);
        if access == .SHADER_WRITE return cast(MTLStages) MTLStage.Dispatch;
        if access == .TRANSFER_READ return cast(MTLStages) MTLStage.Blit;
        if access == .TRANSFER_WRITE return cast(MTLStages) MTLStage.Blit;
        return cast(MTLStages) MTLStage.All;
    }

    if current_render_encoder == null {
        log_error("gpu_render_pass_transition: no active render encoder; transition % -> % cannot be encoded on Metal4", before, after);
        return;
    }

    before_stages := access_to_mtl_stages(before);
    after_stages := access_to_mtl_stages(after);
    if before_stages == 0 || after_stages == 0 return;

    MTL4CommandEncoder.barrierAfterStages(
        cast(*MTL4CommandEncoder) current_render_encoder,
        before_stages,
        after_stages,
        cast(MTL4VisibilityOptions) MTL4VisibilityOption.Device
    );

    end_current_render_encoder(cmd_info);
}

gpu_submit :: (cmd_buff: Gpu_Command_Buffer, signals: [] Gpu_Timeline_Pair = .[], waits: [] Gpu_Timeline_Pair = .[]) {
    cmd_info := get_cmd_info(cmd_buff);
    return_if_null(cmd_info);

    queue := get_queue(cmd_info.queue);
    return_if_null(queue);

    // End any active encoder
    end_current_compute_encoder(cmd_info);
    end_current_render_encoder(cmd_info);

    // End the command buffer recording
    MTL4CommandBuffer.endCommandBuffer(cmd_info.cmd_buffer);

    for waits {
        semaphore := get_semaphore(it.semaphore);
        if semaphore == null || semaphore.mtl_event == null continue;
        MTL4CommandQueue.waitForEvent(queue.mtl4_queue, semaphore.mtl_event, it.value);
    }

    // Submit via MTL4 command queue
    MTL4CommandQueue.commit(queue.mtl4_queue, *cmd_info.cmd_buffer, 1);

    for signals {
        semaphore := get_semaphore(it.semaphore);
        if semaphore == null || semaphore.mtl_event == null continue;
        MTL4CommandQueue.signalEvent(queue.mtl4_queue, semaphore.mtl_event, it.value);
    }

    free_command_buffer(cmd_info);
}

gpu_wait_idle :: () {
    // Wait for all queues to complete using shared events
    for * queues {
        if it.mtl4_queue == null continue;
        // Create a shared event for synchronization
        event := mtl_device.newSharedEvent(mtl_device);
        assert(event != null);
        if event == null then continue;
        defer release(event);

        // Signal the event after all pending work
        signal_value: u64 = 1;
        it.mtl4_queue.signalEvent(it.mtl4_queue, event, signal_value);
        event.waitUntilSignaledValue(event, signal_value, milliseconds=U64_MAX);
    }

    for * live_command_buffers {
        using it;
        assert(it.current_compute_encoder == null);
        assert(it.current_render_encoder == null);
        assert(it.cmd_buffer == null);
    }

    process_deferred_texture_destroys(force = true);
}

gpu_queue_wait_idle :: (queue_handle: Gpu_Queue) {
    queue := get_queue(queue_handle);
    if queue == null || queue.mtl4_queue == null then return;

    // Create a shared event for synchronization
    {
        event := MTLDevice.newSharedEvent(mtl_device);
        assert(event != null);
        defer release(event);

        // Signal the event after all pending work on this queue
        signal_value: u64 = 1;
        MTL4CommandQueue.signalEvent(queue.mtl4_queue, event, signal_value);
        MTLSharedEvent.waitUntilSignaledValue(event, signal_value, milliseconds=U64_MAX);
    }
}

gpu_begin_render_pass :: (cmd: Gpu_Command_Buffer, desc: Gpu_Render_Pass_Desc) -> Gpu_Result {
    cmd_info := get_cmd_info(cmd);
    if cmd_info == null then return .ERROR_INVALID_BUFFER;

    // End any active compute encoder before starting render
    end_current_compute_encoder(cmd_info);

    auto_release_temp();

    // Create MTL4 render pass descriptor
    pass_desc := objc_new_defer_release(MTL4RenderPassDescriptor);

    // Configure color attachments
    color_attachments := MTL4RenderPassDescriptor.colorAttachments(pass_desc);

    render_width: u32 = 0;
    render_height: u32 = 0;

    for desc.color_targets {
        view := get_texture_view(it.view);
        if view == null return .ERROR_INVALID_TEXTURE;
        #if VALIDATION validation_set_texture_view_access(it.view, .COLOR_ATTACHMENT_WRITE);

        if view.mtl_texture != null {
            // Use live Metal texture dimensions (swapchain-backed textures can change independently
            // from cached descriptor metadata).
            render_width = MTLTexture.width(view.mtl_texture).(u32);
            render_height = MTLTexture.height(view.mtl_texture).(u32);
        }

        using color_attachment := MTLRenderPassColorAttachmentDescriptorArray.objectAtIndexedSubscript(color_attachments, it_index.(NSUInteger));
        setTexture(color_attachment, view.mtl_texture);
        setLoadAction(color_attachment, load_op_to_mtl(it.load_op));
        setStoreAction(color_attachment, store_op_to_mtl(it.store_op));
        if it.load_op == .CLEAR {
            setClearColor(color_attachment, {
                red   = it.clear_color._float[0].(float64),
                green = it.clear_color._float[1].(float64),
                blue  = it.clear_color._float[2].(float64),
                alpha = it.clear_color._float[3].(float64),
            });
        }
    }

    // Configure depth attachment if present
    if desc.depth_target.view != 0 {
        view := get_texture_view(desc.depth_target.view);
        if view != null {
            #if VALIDATION validation_set_texture_view_access(desc.depth_target.view, .DEPTH_STENCIL_ATTACHMENT_WRITE);
            if view.mtl_texture != null {
                // Keep viewport/scissor aligned to the actual depth attachment size.
                render_width = MTLTexture.width(view.mtl_texture).(u32);
                render_height = MTLTexture.height(view.mtl_texture).(u32);
            }

            depth_attachment := MTL4RenderPassDescriptor.depthAttachment(pass_desc);
            MTLRenderPassDepthAttachmentDescriptor.setTexture(depth_attachment, view.mtl_texture);
            MTLRenderPassDepthAttachmentDescriptor.setLoadAction(depth_attachment, load_op_to_mtl(desc.depth_target.load_op));
            MTLRenderPassDepthAttachmentDescriptor.setStoreAction(depth_attachment, store_op_to_mtl(desc.depth_target.store_op));
            MTLRenderPassDepthAttachmentDescriptor.setClearDepth(depth_attachment, desc.depth_target.clear_value.depth.(float64));
        }
    }

    // Configure stencil attachment if present
    if desc.stencil_target.view != 0 {
        view := get_texture_view(desc.stencil_target.view);
        if view != null {
            #if VALIDATION validation_set_texture_view_access(desc.stencil_target.view, .DEPTH_STENCIL_ATTACHMENT_WRITE);
            stencil_attachment := MTL4RenderPassDescriptor.stencilAttachment(pass_desc);
            MTLRenderPassStencilAttachmentDescriptor.setTexture(stencil_attachment, view.mtl_texture);
            MTLRenderPassStencilAttachmentDescriptor.setLoadAction(stencil_attachment, load_op_to_mtl(desc.stencil_target.load_op));
            MTLRenderPassStencilAttachmentDescriptor.setStoreAction(stencil_attachment, store_op_to_mtl(desc.stencil_target.store_op));
            MTLRenderPassStencilAttachmentDescriptor.setClearStencil(stencil_attachment, desc.stencil_target.clear_value.stencil);
        }
    }

    // Create the render command encoder
    render_encoder := MTL4CommandBuffer.renderCommandEncoderWithDescriptor(cmd_info.cmd_buffer, pass_desc);

    if render_encoder == null {
        log_error("Could not create render command encoder");
        return .FATAL_ERROR_UNKNOWN;
    }

    cmd_info.current_render_encoder = render_encoder;
    #if VALIDATION {
        cmd_info.current_color_target_count = min(desc.color_targets.count, cmd_info.current_color_target_views.count);
        for color_i: 0..cmd_info.current_color_target_count-1 {
            cmd_info.current_color_target_views[color_i] = desc.color_targets[color_i].view;
        }
        for color_i: cmd_info.current_color_target_count .. cmd_info.current_color_target_views.count-1 {
            cmd_info.current_color_target_views[color_i] = 0;
        }
        cmd_info.current_depth_target_view = desc.depth_target.view;
        cmd_info.current_stencil_target_view = desc.stencil_target.view;
    }
    //cmd_info.render_width = render_width;
    //cmd_info.render_height = render_height;

    // TODO: are these needed for a new render encoder?

    // Set default viewport and scissor
    render_encoder.setViewport(render_encoder, {
        originX = 0, originY = 0,
        width = render_width.(float64), height = render_height.(float64),
        znear = 0, zfar = 1,
    });

    render_encoder.setScissorRect(render_encoder, { 0, 0, render_width.(NSUInteger), render_height.(NSUInteger), });

    return .SUCCESS;
}

gpu_end_render_pass :: (cmd: Gpu_Command_Buffer) {
    cmd_info := get_cmd_info(cmd);
    if cmd_info == null then return;

    end_current_render_encoder(cmd_info);
    #if VALIDATION clear_current_render_pass_views(cmd_info);
}

gpu_end_render_pass_with_transition :: (cmd: Gpu_Command_Buffer, before: Pass_Access, after: Pass_Access) {
    using cmd_info := get_cmd_info(cmd);
    if cmd_info == null then return;

    if current_render_encoder != null {
        #if VALIDATION update_current_render_pass_views_access(cmd_info, after);
        gpu_render_pass_transition(cmd, before, after);
        return;
    }
}

gpu_set_depth_stencil_state :: (cmd: Gpu_Command_Buffer, desc: Gpu_Depth_Stencil_Desc) {
    using cmd_info := get_cmd_info(cmd);
    if cmd_info == null || cmd_info.current_render_encoder == null then return;

    // Create depth stencil state
    depth_desc := objc_new_defer_release(MTLDepthStencilDescriptor);

    // Match Vulkan semantics: .NEVER means depth testing disabled, not "always fail".
    depth_compare := ifx desc.depth_test == .NEVER then MTLCompareFunction.Always else compare_op_to_mtl(desc.depth_test);
    MTLDepthStencilDescriptor.setDepthCompareFunction(depth_desc, depth_compare);

    // Set depth write enable
    depth_write := (desc.depth_mode & .WRITE) != 0;
    MTLDepthStencilDescriptor.setDepthWriteEnabled(depth_desc, ifx depth_write then YES else NO);

    // Configure front face stencil if needed
    if desc.stencil_front.test != .NEVER || desc.stencil_back.test != .NEVER {
        front_stencil := MTLDepthStencilDescriptor.frontFaceStencil(depth_desc);
        MTLStencilDescriptor.setStencilCompareFunction(front_stencil, compare_op_to_mtl(desc.stencil_front.test));
        MTLStencilDescriptor.setStencilFailureOperation(front_stencil, stencil_op_to_mtl(desc.stencil_front.fail_op));
        MTLStencilDescriptor.setDepthFailureOperation(front_stencil, stencil_op_to_mtl(desc.stencil_front.depth_fail_op));
        MTLStencilDescriptor.setDepthStencilPassOperation(front_stencil, stencil_op_to_mtl(desc.stencil_front.pass_op));
        MTLStencilDescriptor.setReadMask(front_stencil, desc.stencil_read_mask.(u32));
        MTLStencilDescriptor.setWriteMask(front_stencil, desc.stencil_write_mask.(u32));

        back_stencil := MTLDepthStencilDescriptor.backFaceStencil(depth_desc);
        MTLStencilDescriptor.setStencilCompareFunction(back_stencil, compare_op_to_mtl(desc.stencil_back.test));
        MTLStencilDescriptor.setStencilFailureOperation(back_stencil, stencil_op_to_mtl(desc.stencil_back.fail_op));
        MTLStencilDescriptor.setDepthFailureOperation(back_stencil, stencil_op_to_mtl(desc.stencil_back.depth_fail_op));
        MTLStencilDescriptor.setDepthStencilPassOperation(back_stencil, stencil_op_to_mtl(desc.stencil_back.pass_op));
        MTLStencilDescriptor.setReadMask(back_stencil, desc.stencil_read_mask.(u32));
        MTLStencilDescriptor.setWriteMask(back_stencil, desc.stencil_write_mask.(u32));
    }

    // Create depth stencil state
    depth_state := MTLDevice.newDepthStencilStateWithDescriptor(mtl_device, depth_desc);
    if depth_state != null {
        MTL4RenderCommandEncoder.setDepthStencilState(cmd_info.current_render_encoder, depth_state);
        release(depth_state);
    }

    // Set depth bias if needed
    if desc.depth_bias != 0 || desc.depth_bias_slope_factor != 0 {
        MTL4RenderCommandEncoder.setDepthBias(current_render_encoder, desc.depth_bias, desc.depth_bias_slope_factor, desc.depth_bias_clamp);
    }

    // Set stencil reference value
    if desc.stencil_front.reference != 0 || desc.stencil_back.reference != 0 {
        MTL4RenderCommandEncoder.setStencilFrontReferenceValue(current_render_encoder, desc.stencil_front.reference.(u32), desc.stencil_back.reference.(u32));
    }
}

return_result_if :: (cond: bool, result: Gpu_Result, message: string, args: ..Any) -> Gpu_Result #expand {
    if cond {
        log_error(message, ..args);
        return,invoker result;
    }
}

gpu_set_pipeline :: (cmd: Gpu_Command_Buffer, pipeline_handle: Gpu_Pipeline) -> Gpu_Result {
    using cmd_info := get_cmd_info(cmd);
    return_result_if(cmd_info == null, .ERROR_INVALID_BUFFER, "gpu_set_pipeline: invalid command buffer handle %", cmd);

    pipeline := pool_get(live_pipelines, pipeline_handle);
    return_result_if(pipeline == null, .ERROR_INVALID_PIPELINE, "gpu_set_pipeline: invalid pipeline handle %", pipeline_handle);

    // Store the current pipeline in the command buffer info for later use during dispatch/draw
    current_pipeline = pipeline_handle;

    // Set the pipeline on the appropriate encoder
    if #complete pipeline.type == {

    case .GRAPHICS;
        return_result_if(current_render_encoder == null, .ERROR_INVALID_BUFFER, "gpu_set_pipeline: no current render encoder for graphics pipeline %", pipeline_handle);
        return_result_if(pipeline.mtl_render_pipeline == null, .ERROR_INVALID_PIPELINE, "gpu_set_pipeline: invalid render pipeline for graphics pipeline %", pipeline_handle);

        current_render_encoder.setRenderPipelineState(current_render_encoder, pipeline.mtl_render_pipeline);
        current_render_encoder.setFrontFacingWinding(current_render_encoder, .CounterClockwise);

        mtl_cull_mode: MTLCullMode = .None;
        if #complete pipeline.raster_desc.cull == {
        case .NONE; mtl_cull_mode = .None;
        case .CCW;  mtl_cull_mode = .Front;
        case .CW;   mtl_cull_mode = .Back;
        case. ALL; assert(false, "TODO: implement Cull.ALL");
        }
        current_render_encoder.setCullMode(current_render_encoder, mtl_cull_mode);

    case .COMPUTE;
        ensure_compute_encoder(cmd_info);
        return_result_if(current_compute_encoder == null, .ERROR_INVALID_BUFFER, "gpu_set_pipeline: no current compute encoder for compute pipeline %", pipeline_handle);
        return_result_if(pipeline.mtl_compute_pipeline == null, .ERROR_INVALID_PIPELINE, "gpu_set_pipeline: invalid compute pipeline for compute pipeline %", pipeline_handle);

        current_compute_encoder.setComputePipelineState(current_compute_encoder, pipeline.mtl_compute_pipeline);

    }

    return .SUCCESS;
}

gpu_draw_instanced :: (cmd: Gpu_Command_Buffer, vertex_data: Gpu_Ptr, pixel_data: Gpu_Ptr, vertex_count: u32, instance_count: u32) -> Gpu_Result {
    using cmd_info := get_cmd_info(cmd);
    if cmd_info == null || cmd_info.current_render_encoder == null then return .ERROR_INVALID_PIPELINE /* TODO probably the wrong error */;

    pipeline := pool_get(live_pipelines, cmd_info.current_pipeline);
    if pipeline == null || pipeline.mtl_render_pipeline == null then return .ERROR_INVALID_PIPELINE /* TODO probably the wrong error */;

    if vertex_data == 0 {
        // Fragment-only direct payload path used by transpiled fullscreen effects where
        // the vertex stage has no resource reads and fragment expects buffer(0) as payload.
        vertex_table := bindless_lease_argument_table();
        fragment_table := bindless_lease_argument_table();
        if vertex_table == null || fragment_table == null then return .FATAL_ERROR_UNKNOWN;

        vertex_table.setAddress(vertex_table, cast(MTLGPUAddress) pixel_data, 0);
        fragment_table.setAddress(fragment_table, cast(MTLGPUAddress) pixel_data, 0);
        current_render_encoder.setArgumentTable(current_render_encoder, vertex_table, cast(MTLRenderStages) MTLRenderStage.Vertex);
        current_render_encoder.setArgumentTable(current_render_encoder, fragment_table, cast(MTLRenderStages) MTLRenderStage.Fragment);
    } else {
        // TODO: we might need more than one indirect buffer per queue per frame, if we're submitting lots of command buffers.
        // each frame/queue pair could draw from a pair of unused indirect buffers, and return them when the frame is over.
        indirect_buffer := get_indirect_params_buffer(get_queue(cmd_info.queue), vertex_data, pixel_data);

        // Set argument table with buffer addresses
        table := bindless_lease_argument_table();
        if table == null then return .FATAL_ERROR_UNKNOWN;
        table.setAddress(table, indirect_buffer.gpuAddress(indirect_buffer), 0);
        current_render_encoder.setArgumentTable(current_render_encoder, table, cast(MTLRenderStages)(MTLRenderStage.Vertex | .Fragment));
    }

    current_render_encoder.drawPrimitives(current_render_encoder, .Triangle, 0, vertex_count.(NSUInteger), instance_count.(NSUInteger));

    return .SUCCESS;
}

// Binds buffer(0) directly to a single GPU address for both vertex and fragment stages.
// Useful for shaders that expect a direct storage/uniform buffer ABI instead of sgpu's
// indirect {vertex_params, fragment_params} table layout.
gpu_draw_instanced_direct :: (cmd: Gpu_Command_Buffer, data: Gpu_Ptr, vertex_count: u32, instance_count: u32) -> Gpu_Result {
    using cmd_info := get_cmd_info(cmd);
    if cmd_info == null || cmd_info.current_render_encoder == null then return .ERROR_INVALID_PIPELINE;

    pipeline := pool_get(live_pipelines, cmd_info.current_pipeline);
    if pipeline == null || pipeline.mtl_render_pipeline == null then return .ERROR_INVALID_PIPELINE;

    vertex_table := bindless_lease_argument_table();
    fragment_table := bindless_lease_argument_table();
    if vertex_table == null || fragment_table == null then return .FATAL_ERROR_UNKNOWN;

    vertex_table.setAddress(vertex_table, cast(MTLGPUAddress) data, 0);
    fragment_table.setAddress(fragment_table, cast(MTLGPUAddress) data, 0);
    current_render_encoder.setArgumentTable(current_render_encoder, vertex_table, cast(MTLRenderStages) MTLRenderStage.Vertex);
    current_render_encoder.setArgumentTable(current_render_encoder, fragment_table, cast(MTLRenderStages) MTLRenderStage.Fragment);

    current_render_encoder.drawPrimitives(current_render_encoder, .Triangle, 0, vertex_count.(NSUInteger), instance_count.(NSUInteger));
    return .SUCCESS;
}

gpu_draw_instanced_indirect :: (cmd: Gpu_Command_Buffer, vertex_data: Gpu_Ptr, pixel_data: Gpu_Ptr, args: Gpu_Ptr) -> Gpu_Result {
    using cmd_info := get_cmd_info(cmd);
    if cmd_info == null || cmd_info.current_render_encoder == null then return .ERROR_INVALID_PIPELINE;

    pipeline := pool_get(live_pipelines, cmd_info.current_pipeline);
    if pipeline == null || pipeline.mtl_render_pipeline == null then return .ERROR_INVALID_PIPELINE;

    if vertex_data == 0 {
        vertex_table := bindless_lease_argument_table();
        fragment_table := bindless_lease_argument_table();
        if vertex_table == null || fragment_table == null then return .FATAL_ERROR_UNKNOWN;

        vertex_table.setAddress(vertex_table, cast(MTLGPUAddress) pixel_data, 0);
        fragment_table.setAddress(fragment_table, cast(MTLGPUAddress) pixel_data, 0);
        current_render_encoder.setArgumentTable(current_render_encoder, vertex_table, cast(MTLRenderStages) MTLRenderStage.Vertex);
        current_render_encoder.setArgumentTable(current_render_encoder, fragment_table, cast(MTLRenderStages) MTLRenderStage.Fragment);
    } else {
        indirect_buffer := get_indirect_params_buffer(get_queue(cmd_info.queue), vertex_data, pixel_data);
        table := bindless_lease_argument_table();
        if table == null then return .FATAL_ERROR_UNKNOWN;
        table.setAddress(table, indirect_buffer.gpuAddress(indirect_buffer), 0);
        current_render_encoder.setArgumentTable(current_render_encoder, table, cast(MTLRenderStages)(MTLRenderStage.Vertex | .Fragment));
    }

    current_render_encoder.drawPrimitives(current_render_encoder, .Triangle, cast(MTLGPUAddress) args);
    return .SUCCESS;
}

Indirect_Params :: struct {
    vertex_params: *void;
    fragment_params: *void;
    compute_params: *void;
}

get_indirect_params_buffer :: (using queue: *Queue, vertex_data: Gpu_Ptr, fragment_data: Gpu_Ptr, compute_data: Gpu_Ptr = 0) -> *MTLBuffer {
    index := frame_index % MAX_FRAMES_IN_FLIGHT;

    buf := indirect_param_buffers[index];
    assert(buf != null);

    cpu := cast(*Indirect_Params)buf.contents(buf);
    cpu.vertex_params   = xx vertex_data;
    cpu.fragment_params = xx fragment_data;
    cpu.compute_params  = xx compute_data;

    return buf;
}

gpu_draw_indexed_instanced :: (cmd: Gpu_Command_Buffer, vertex_data: Gpu_Ptr, pixel_data: Gpu_Ptr, index_data: Gpu_Ptr, index_count: u32, instance_count: u32, index_size: u32 = size_of(u32)) -> Gpu_Result {
    cmd_info := get_cmd_info(cmd);
    if cmd_info == null || cmd_info.current_render_encoder == null {
        log_error("gpu_draw_indexed_instanced: cmd_info or cmd_info.current_render_encoder is null");
        return .ERROR_INVALID_BUFFER;
    }

    using cmd_info;

    pipeline := pool_get(live_pipelines, cmd_info.current_pipeline);
    if pipeline == null || pipeline.mtl_render_pipeline == null {
        log_error("gpu_draw_indexed_instanced: pipeline is null or pipeline.mtl_render_pipeline is null");
        return .ERROR_INVALID_PIPELINE;
    }

    // TODO: we might need more than one indirect buffer per queue per frame, if we're submitting lots of command buffers.
    // each frame/queue pair could draw from a pair of unused indirect buffers, and return them when the frame is over.
    indirect_buffer := get_indirect_params_buffer(get_queue(cmd_info.queue), vertex_data, pixel_data);

    // Set argument table with buffer addresses
    indirect_gpu := indirect_buffer.gpuAddress(indirect_buffer);
    table := bindless_lease_argument_table();
    if table == null then return .FATAL_ERROR_UNKNOWN;
    table.setAddress(table, indirect_gpu, 0);
    current_render_encoder.setArgumentTable(current_render_encoder, table, cast(MTLRenderStages)(MTLRenderStage.Vertex | .Fragment));

    if index_size != 4 && index_size != 2 then return .ERROR_INVALID_VERTEX_INDEX_SIZE;

    index_type: MTLIndexType = ifx index_size == 4 then .UInt32 else .UInt16;

    // Metal 4 uses GPU addresses for index buffers
    // The index_data is already a Gpu_Ptr (GPU address), so we use it directly
    index_buffer_address := cast(MTLGPUAddress) index_data;
    index_buffer_length := (index_count * index_size).(NSUInteger);

    MTL4RenderCommandEncoder.drawIndexedPrimitives(
        cmd_info.current_render_encoder,
        .Triangle,
        index_count.(NSUInteger),
        index_type,
        index_buffer_address,
        index_buffer_length,
        instance_count.(NSUInteger)
    );

    return .SUCCESS;
}

gpu_draw_indexed_indirect :: (cmd: Gpu_Command_Buffer, vertex_data: Gpu_Ptr, pixel_data: Gpu_Ptr, index_data: Gpu_Ptr, args: Gpu_Ptr, index_size: u32 = size_of(u32)) -> Gpu_Result {
    cmd_info := get_cmd_info(cmd);
    if cmd_info == null || cmd_info.current_render_encoder == null {
        log_error("gpu_draw_indexed_indirect: cmd_info or cmd_info.current_render_encoder is null");
        return .ERROR_INVALID_BUFFER;
    }

    using cmd_info;

    pipeline := pool_get(live_pipelines, cmd_info.current_pipeline);
    if pipeline == null || pipeline.mtl_render_pipeline == null {
        log_error("gpu_draw_indexed_indirect: pipeline is null or pipeline.mtl_render_pipeline is null");
        return_error(.ERROR_INVALID_PIPELINE, "gpu_draw_indexed_indirect: invalid graphics pipeline %", cmd_info.current_pipeline);
    }

    indirect_params := get_indirect_params_snapshot(cmd_info, vertex_data, pixel_data);
    if indirect_params.buffer == null then return_error(.FATAL_ERROR_UNKNOWN, "gpu_draw_indexed_indirect: failed to lease indirect params snapshot");

    table := bindless_lease_argument_table(cmd_info.queue, cmd_info.scratch_slot, cmd_info.submission_value);
    if table == null then return_error(.FATAL_ERROR_UNKNOWN, "gpu_draw_indexed_indirect: failed to lease argument table");
    table.setAddress(table, indirect_params.gpu_address, 0);
    current_render_encoder.setArgumentTable(current_render_encoder, table, cast(MTLRenderStages)(MTLRenderStage.Vertex | .Fragment));

    if index_size != 4 && index_size != 2 then return_error(.ERROR_INVALID_VERTEX_INDEX_SIZE, "gpu_draw_indexed_indirect: unsupported index size %", index_size);
    index_type: MTLIndexType = ifx index_size == 4 then .UInt32 else .UInt16;

    range_result, index_range := find_memory_range(index_data);
    if range_result != .SUCCESS then return_error(range_result, "gpu_draw_indexed_indirect: invalid index buffer GPU pointer %", index_data);

    index_buffer_address := cast(MTLGPUAddress) index_data;
    index_buffer_length := (index_range.end - index_data).(NSUInteger);

    MTL4RenderCommandEncoder.drawIndexedPrimitives(
        cmd_info.current_render_encoder,
        .Triangle,
        index_type,
        index_buffer_address,
        index_buffer_length,
        cast(MTLGPUAddress) args
    );

    return .SUCCESS;
}

Gpu_Timeline_Pair :: struct {
    semaphore: Gpu_Semaphore;
    value: u64;
}

#scope_module

did_log_indirect_params_once := false;

init_queues :: () {
    auto_release_temp();

    create_command_queue :: (debug_label: string) -> *MTL4CommandQueue {
        desc := objc_new_defer_release(MTL4CommandQueueDescriptor);
        desc.setLabel(desc, to_temp_nsstring(debug_label));
        error: *NSError = null;
        cmd_queue := MTLDevice.newMTL4CommandQueueWithDescriptor(mtl_device, desc, *error);
        log_error_if_not_null(error);
        return cmd_queue;
    }

    create_command_allocator :: (debug_label: string) -> *MTL4CommandAllocator {
        desc := objc_new_defer_release(MTL4CommandAllocatorDescriptor);
        desc.setLabel(desc, to_temp_nsstring(debug_label));
        error: *NSError = null;
        cmd_allocator := MTLDevice.newCommandAllocatorWithDescriptor(mtl_device, desc, *error);
        log_error_if_not_null(error);
        return cmd_allocator;
    }

    // Create MTL4 command queues for each type
    mtl4_desc := objc_new_defer_release(MTL4CommandQueueDescriptor);

    queue_index := 0;

    init_queue :: (queue: *Queue, type: Gpu_Queue_Type, index_in_type: u32) {
        queue.type = type;
        queue.index_in_type = index_in_type;
        queue.mtl4_queue = create_command_queue(tprint("%", type));
        for i: 0..MAX_FRAMES_IN_FLIGHT-1 {
            queue.command_allocators[i] = create_command_allocator(tprint("%_alloc_%", type, i));
            queue.command_allocator_reset_frame[i] = U64_MAX;
            queue.command_buffers[i] = mtl_device.newCommandBuffer(mtl_device);
            assert(queue.command_buffers[i] != null, "Failed to create persistent command buffer for % slot %", type, i);
            buf := mtl_device.newBufferWithLength(mtl_device, size_of(Indirect_Params), xx MTLResource.StorageModeShared);
            buf.setLabel(buf, to_temp_nsstring(tprint("sgpu indirect params (%) %", type, i)));
            add_to_residency(buf);
            queue.indirect_param_buffers[i] = buf;
        }
        attach_residency_to_queue(queue.mtl4_queue);
    }

    // MAIN queue
    {
        queue := *queues[queue_index]; queue_index += 1;
        init_queue(queue, .MAIN, 0);
    }

    // COMPUTE queues (4 of them, but Metal doesn't really distinguish - they all go to same HW)
    for i: 0..MAX_COMPUTE_QUEUES-1 {
        queue := *queues[queue_index]; queue_index += 1;
        init_queue(queue, .COMPUTE, i.(u32));
    }

    // TRANSFER queues (2 of them)
    for i: 0..MAX_TRANSFER_QUEUES-1 {
        queue := *queues[queue_index]; queue_index += 1;
        init_queue(queue, .TRANSFER, i.(u32));
    }
}

shutdown_queues :: () {
    for * queues {
        release_and_set_null(*it.mtl4_queue);
        for allocator: it.command_allocators {
            if allocator release(allocator);
        }
        for cmd_buffer: it.command_buffers {
            if cmd_buffer release(cmd_buffer);
        }
        for indirect_buffer: it.indirect_param_buffers {
            if indirect_buffer {
                remove_from_residency(indirect_buffer);
                release(indirect_buffer);
            }
        }
        it.* = {};
    }
}

get_queue :: (queue_handle: Gpu_Queue) -> *Queue {
    queue_index := queue_handle - 1;
    if queue_index < 0 || queue_index >= queues.count return null;
    return *queues[queue_index];
}

get_cmd_info :: (cmd: Gpu_Command_Buffer) -> *Command_Buffer_Info {
    index := cast(s64) cmd - 1;
    if index < 0 || index >= live_command_buffers.count return null;
    return *live_command_buffers[index];
}

ensure_compute_encoder :: (using cmd_info: *Command_Buffer_Info) -> *MTL4ComputeCommandEncoder {
    assert(cmd_info != null);
    if current_compute_encoder != null return current_compute_encoder;
    current_compute_encoder = cmd_buffer.computeCommandEncoder(cmd_buffer);
    return current_compute_encoder;
}

end_current_compute_encoder :: (using cmd_info: *Command_Buffer_Info) {
    assert(cmd_info != null);

    if current_compute_encoder == null return;
    current_compute_encoder.endEncoding(current_compute_encoder);
    current_compute_encoder = null;
}

end_current_render_encoder :: (using cmd_info: *Command_Buffer_Info) {
    assert(cmd_info != null);

    if current_render_encoder == null return;
    current_render_encoder.endEncoding(current_render_encoder);
    current_render_encoder = null;
}

// Helper functions for Metal enum conversions
load_op_to_mtl :: (op: Load_Op) -> MTLLoadAction {
    if op == {
        case .LOAD;      return .Load;
        case .CLEAR;     return .Clear;
        case .DONT_CARE; return .DontCare;
    }
    return .DontCare;
}

store_op_to_mtl :: (op: Store_Op) -> MTLStoreAction {
    if op == {
        case .STORE;     return .Store;
        case .DONT_CARE; return .DontCare;
    }
    return .DontCare;
}

compare_op_to_mtl :: (op: Op) -> MTLCompareFunction {
    if op == {
        case .NEVER;            return .Never;
        case .LESS;             return .Less;
        case .EQUAL;            return .Equal;
        case .LESS_OR_EQUAL;    return .LessEqual;
        case .GREATER;          return .Greater;
        case .NOT_EQUAL;        return .NotEqual;
        case .GREATER_OR_EQUAL; return .GreaterEqual;
        case .ALWAYS;           return .Always;
    }
    return .Always;
}

stencil_op_to_mtl :: (op: Stencil_Op) -> MTLStencilOperation {
    if op == {
        case .KEEP;                return .Keep;
        case .ZERO;                return .Zero;
        case .REPLACE;             return .Replace;
        case .INVERT;              return .Invert;
        case .INCREMENT_AND_CLAMP; return .IncrementClamp;
        case .DECREMENT_AND_CLAMP; return .DecrementClamp;
        case .INCREMENT_AND_WRAP;  return .IncrementWrap;
        case .DECREMENT_AND_WARP;  return .DecrementWrap;
    }
    return .Keep;
}

Command_Buffer_Info :: struct {
    cmd_buffer: *MTL4CommandBuffer;
    queue: Gpu_Queue;
    current_compute_encoder: *MTL4ComputeCommandEncoder;
    current_render_encoder: *MTL4RenderCommandEncoder;
    current_pipeline: Gpu_Pipeline;
    #if VALIDATION {
        current_color_target_views: [8]Gpu_Texture_View;
        current_color_target_count: s64;
        current_depth_target_view: Gpu_Texture_View;
        current_stencil_target_view: Gpu_Texture_View;
    }
}

free_command_buffer :: (using cmd_info: *Command_Buffer_Info) {
    assert(cmd_buffer != null);
    assert(current_render_encoder == null, "free_command_buffer had active render encoder: cmd_info = %", cmd_info);
    cmd_buffer = null;
}

#if VALIDATION {
clear_current_render_pass_views :: (cmd_info: *Command_Buffer_Info) {
    cmd_info.current_color_target_count = 0;
    for *cmd_info.current_color_target_views it.* = 0;
    cmd_info.current_depth_target_view = 0;
    cmd_info.current_stencil_target_view = 0;
}

update_current_render_pass_views_access :: (cmd_info: *Command_Buffer_Info, access: Pass_Access) {
    for color_i: 0..cmd_info.current_color_target_count-1 {
        validation_set_texture_view_access(cmd_info.current_color_target_views[color_i], access);
    }
    validation_set_texture_view_access(cmd_info.current_depth_target_view, access);
    validation_set_texture_view_access(cmd_info.current_stencil_target_view, access);
}
}

Queue :: struct {
    mtl4_queue: *MTL4CommandQueue;
    index_in_type: u32;
    type: Gpu_Queue_Type;
    command_allocators: [MAX_FRAMES_IN_FLIGHT]*MTL4CommandAllocator;
    command_allocator_reset_frame: [MAX_FRAMES_IN_FLIGHT] u64;
    command_buffers: [MAX_FRAMES_IN_FLIGHT]*MTL4CommandBuffer;
    indirect_param_buffers: [MAX_FRAMES_IN_FLIGHT]*MTLBuffer;
}

live_command_buffers: [..] Command_Buffer_Info;
queues: [MAX_COMPUTE_QUEUES + MAX_TRANSFER_QUEUES + 1] Queue;


stage_to_mtl_stages :: (stage: Stage) -> MTLStages {
    if stage == {
        case .COMPUTE_SHADER; return cast(MTLStages) MTLStage.Dispatch;
        case .PIXEL_SHADER; return cast(MTLStages) MTLStage.Fragment;
        case .EARLY_FRAGMENT_TESTS; return cast(MTLStages) MTLStage.Fragment;
        case .LATE_FRAGMENT_TESTS; return cast(MTLStages) MTLStage.Fragment;
        case .COLOR_ATTACHMENT_OUTPUT; return cast(MTLStages) MTLStage.Fragment;
        case .VERTEX_SHADER; return cast(MTLStages) MTLStage.Vertex;
        case .TRANSFER; return cast(MTLStages) MTLStage.Blit;
        case .ALL; return cast(MTLStages) MTLStage.All;
        case; log_error("gpu_barrier: unsupported Metal stage mapping for src/dst stage %; falling back to MTLStage.All", stage);
    }
    return cast(MTLStages) MTLStage.All;
}
