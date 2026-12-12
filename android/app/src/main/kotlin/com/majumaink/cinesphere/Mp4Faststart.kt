package com.majumaink.cinesphere

import android.util.Log
import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Relocates the moov atom from the end of an MP4 file to the beginning,
 * enabling proper seeking and streaming. This implements the "faststart"
 * optimization that fixes the issue where seeking restarts the video.
 */
object Mp4Faststart {
    private const val TAG = "Mp4Faststart"
    
    fun optimize(inputPath: String): Boolean {
        val outputPath = "$inputPath.faststart.mp4"
        var inputFile: RandomAccessFile? = null
        var outputFile: RandomAccessFile? = null
        
        try {
            val input = File(inputPath)
            if (!input.exists() || input.length() == 0L) {
                Log.w(TAG, "Input file does not exist or is empty: $inputPath")
                return false
            }
            
            inputFile = RandomAccessFile(input, "r")
            val fileSize = inputFile.length()
            
            // Find moov and mdat atoms
            val atoms = findAtoms(inputFile, fileSize)
            if (atoms.moovOffset == -1L || atoms.mdatOffset == -1L) {
                Log.w(TAG, "Could not find moov or mdat atoms in $inputPath")
                return false
            }
            
            // If moov is already at the beginning (before mdat), no need to optimize
            if (atoms.moovOffset < atoms.mdatOffset) {
                Log.i(TAG, "MP4 is already optimized (moov before mdat): $inputPath")
                return true
            }
            
            Log.i(TAG, "Relocating moov atom from offset ${atoms.moovOffset} to beginning")
            
            // Create optimized file
            outputFile = RandomAccessFile(File(outputPath), "rw")
            
            // Write ftyp atom first (if exists)
            if (atoms.ftypOffset != -1L && atoms.ftypSize > 0) {
                inputFile.seek(atoms.ftypOffset)
                val ftypData = ByteArray(atoms.ftypSize.toInt())
                inputFile.readFully(ftypData)
                outputFile.write(ftypData)
            }
            
            // Write moov atom second
            inputFile.seek(atoms.moovOffset)
            val moovData = ByteArray(atoms.moovSize.toInt())
            inputFile.readFully(moovData)
            
            // Update chunk offsets in moov atom (stco/co64 atoms)
            val offsetShift = atoms.moovSize
            updateChunkOffsets(moovData, offsetShift)
            
            outputFile.write(moovData)
            
            // Write mdat and remaining atoms
            inputFile.seek(atoms.mdatOffset)
            val remaining = fileSize - atoms.mdatOffset
            copyData(inputFile, outputFile, remaining)
            
            inputFile.close()
            outputFile.close()
            
            // Replace original with optimized file
            input.delete()
            File(outputPath).renameTo(input)
            
            Log.i(TAG, "Successfully optimized MP4 for seeking: $inputPath")
            return true
            
        } catch (e: Exception) {
            Log.e(TAG, "Failed to optimize MP4: ${e.message}", e)
            try { File(outputPath).delete() } catch (_: Exception) {}
            return false
        } finally {
            try { inputFile?.close() } catch (_: Exception) {}
            try { outputFile?.close() } catch (_: Exception) {}
        }
    }
    
    private data class Mp4Atoms(
        val ftypOffset: Long,
        val ftypSize: Long,
        val moovOffset: Long,
        val moovSize: Long,
        val mdatOffset: Long
    )
    
    private fun findAtoms(file: RandomAccessFile, fileSize: Long): Mp4Atoms {
        var ftypOffset = -1L
        var ftypSize = 0L
        var moovOffset = -1L
        var moovSize = 0L
        var mdatOffset = -1L
        
        file.seek(0)
        var offset = 0L
        
        while (offset < fileSize) {
            if (fileSize - offset < 8) break
            
            file.seek(offset)
            val sizeBytes = ByteArray(4)
            file.readFully(sizeBytes)
            var atomSize = ByteBuffer.wrap(sizeBytes).order(ByteOrder.BIG_ENDIAN).int.toLong()
            
            val typeBytes = ByteArray(4)
            file.readFully(typeBytes)
            val atomType = String(typeBytes, Charsets.US_ASCII)
            
            if (atomSize == 1L) {
                // 64-bit size
                val largeSizeBytes = ByteArray(8)
                file.readFully(largeSizeBytes)
                atomSize = ByteBuffer.wrap(largeSizeBytes).order(ByteOrder.BIG_ENDIAN).long
            }
            
            if (atomSize < 8 || atomSize > fileSize) {
                Log.w(TAG, "Invalid atom size $atomSize for type $atomType at offset $offset")
                break
            }
            
            when (atomType) {
                "ftyp" -> {
                    ftypOffset = offset
                    ftypSize = atomSize
                }
                "moov" -> {
                    moovOffset = offset
                    moovSize = atomSize
                }
                "mdat" -> {
                    mdatOffset = offset
                }
            }
            
            offset += atomSize
        }
        
        return Mp4Atoms(ftypOffset, ftypSize, moovOffset, moovSize, mdatOffset)
    }
    
    private fun updateChunkOffsets(moovData: ByteArray, offsetShift: Long) {
        // Find and update stco (32-bit chunk offsets) and co64 (64-bit chunk offsets) atoms
        var i = 0
        while (i < moovData.size - 8) {
            val type = String(moovData.sliceArray(i + 4 until i + 8), Charsets.US_ASCII)
            
            if (type == "stco" && i + 16 < moovData.size) {
                // stco atom: 4 bytes size + 4 bytes type + 1 byte version + 3 bytes flags + 4 bytes entry count
                val entryCount = ByteBuffer.wrap(moovData, i + 12, 4).order(ByteOrder.BIG_ENDIAN).int
                var offsetPos = i + 16
                
                for (j in 0 until entryCount) {
                    if (offsetPos + 4 > moovData.size) break
                    val oldOffset = ByteBuffer.wrap(moovData, offsetPos, 4).order(ByteOrder.BIG_ENDIAN).int.toLong()
                    val newOffset = oldOffset + offsetShift
                    ByteBuffer.wrap(moovData, offsetPos, 4).order(ByteOrder.BIG_ENDIAN).putInt(newOffset.toInt())
                    offsetPos += 4
                }
            } else if (type == "co64" && i + 16 < moovData.size) {
                // co64 atom: 64-bit chunk offsets
                val entryCount = ByteBuffer.wrap(moovData, i + 12, 4).order(ByteOrder.BIG_ENDIAN).int
                var offsetPos = i + 16
                
                for (j in 0 until entryCount) {
                    if (offsetPos + 8 > moovData.size) break
                    val oldOffset = ByteBuffer.wrap(moovData, offsetPos, 8).order(ByteOrder.BIG_ENDIAN).long
                    val newOffset = oldOffset + offsetShift
                    ByteBuffer.wrap(moovData, offsetPos, 8).order(ByteOrder.BIG_ENDIAN).putLong(newOffset)
                    offsetPos += 8
                }
            }
            
            i++
        }
    }
    
    private fun copyData(input: RandomAccessFile, output: RandomAccessFile, size: Long) {
        val bufferSize = 1024 * 1024 // 1MB buffer
        val buffer = ByteArray(bufferSize)
        var remaining = size
        
        while (remaining > 0) {
            val toRead = minOf(bufferSize.toLong(), remaining).toInt()
            val read = input.read(buffer, 0, toRead)
            if (read <= 0) break
            output.write(buffer, 0, read)
            remaining -= read
        }
    }
}
