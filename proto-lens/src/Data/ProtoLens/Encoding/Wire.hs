-- | Module defining the individual base wire types (e.g. VarInt, Fixed64).
--
-- They are used to represent the @unknownFields@ within the proto message.
--
-- Upstream docs:
-- <https://developers.google.com/protocol-buffers/docs/encoding#structure>
{-# LANGUAGE BangPatterns #-}
{-# LANGUAGE CPP #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
module Data.ProtoLens.Encoding.Wire
    ( Tag(..)
    , TaggedValue(..)
    , WireValue(..)
    , FieldSet
    , splitTypeAndTag
    , joinTypeAndTag
    , parseFieldSet
    , buildFieldSet
    , buildMessageSet
    , parseTaggedValueFromWire
    , parseMessageSetTaggedValueFromWire
    , parseDelimited
    ) where

import Control.DeepSeq (NFData(..))
import Data.Bits ((.&.), (.|.), shiftL, shiftR)
import qualified Data.ByteString as B
#if !MIN_VERSION_base(4,11,0)
import Data.Semigroup ((<>))
#endif
import Data.Word (Word8, Word32, Word64)

import Data.ProtoLens.Encoding.Bytes
import Data.ProtoLens.Encoding.Parser (bytesRemaining, lookAhead, skipBytes)
import Data.ProtoLens.Encoding.Parser.Internal (remainingRecursionDepth)

-- | A tag that identifies a particular field of the message when converting
-- to/from the wire format.
newtype Tag = Tag { unTag :: Int }
    deriving (Show, Eq, Ord, Num, NFData)

-- | The encoding of some unknown field on the wire.
data WireValue
    = VarInt !Word64
    | Fixed64 !Word64
    | Lengthy !B.ByteString
    | StartGroup
    | EndGroup
    | Fixed32 !Word32
    deriving (Eq, Ord)

-- | A pair of an encoded field and a value.
data TaggedValue = TaggedValue !Tag !WireValue
    deriving (Eq, Ord)

type FieldSet = [TaggedValue]

-- TaggedValue, WireValue and Tag are strict, so their NFData instances are
-- trivial:
instance NFData TaggedValue where
    rnf = (`seq` ())

instance NFData WireValue where
    rnf = (`seq` ())

buildTaggedValue :: TaggedValue -> Builder
buildTaggedValue (TaggedValue tag wv) =
    putVarInt (joinTypeAndTag tag (wireValueToInt wv))
    <> buildWireValue wv

-- builds in legacy MessageSet format.
-- See https://github.com/protocolbuffers/protobuf/blob/dec4939439d9ca2adf2bb14edccf876c2587faf2/src/google/protobuf/descriptor.proto#L444
buildTaggedValueAsMessageSet :: TaggedValue -> Builder
buildTaggedValueAsMessageSet (TaggedValue (Tag t) wv) =
    buildTaggedValue ( TaggedValue 1 StartGroup)
    <> buildTaggedValue (TaggedValue 2 (VarInt $ fromIntegral t))
    <> buildTaggedValue (TaggedValue 3 wv)
    <> buildTaggedValue (TaggedValue 1 EndGroup)

buildWireValue :: WireValue -> Builder
buildWireValue (VarInt w) = putVarInt w
buildWireValue (Fixed64 w) = putFixed64 w
buildWireValue (Fixed32 w) = putFixed32 w
buildWireValue (Lengthy b) =
    putVarInt (fromIntegral $ B.length b)
    <> putBytes b
buildWireValue StartGroup = mempty
buildWireValue EndGroup = mempty

wireValueToInt :: WireValue -> Word8
wireValueToInt VarInt{} = 0
wireValueToInt Fixed64{} = 1
wireValueToInt Lengthy{} = 2
wireValueToInt StartGroup{} = 3
wireValueToInt EndGroup{} = 4
wireValueToInt Fixed32{} = 5

parseTaggedValue :: Parser TaggedValue
parseTaggedValue = getVarInt >>= parseTaggedValueFromWire

parseTaggedValueFromWire :: Word64 -> Parser TaggedValue
parseTaggedValueFromWire t =
    let (tag, w) = splitTypeAndTag t
    in TaggedValue tag <$> case w of
        0 -> VarInt <$> getVarInt
        1 -> Fixed64 <$> getFixed64
        2 -> Lengthy <$> do
                len <- getVarInt
                getBytes $ fromIntegral len
        3 -> return StartGroup
        4 -> return EndGroup
        5 -> Fixed32 <$> getFixed32
        _ -> fail $ "Unknown wire type " ++ show w

parseMessageSetTaggedValueFromWire :: Word64 -> Parser TaggedValue
parseMessageSetTaggedValueFromWire t =
    parseTaggedValueFromWire t >>= \v -> case v of
        TaggedValue 1 StartGroup -> parseTaggedValue >>= \ft -> case ft of
            TaggedValue 2 (VarInt f) -> parseTaggedValue >>= \dt -> case dt of
                TaggedValue 3 (Lengthy b) -> parseTaggedValue >>= \et -> case et of
                    TaggedValue 1 EndGroup -> return $ TaggedValue (Tag $ fromIntegral f) (Lengthy b)
                    _ -> fail "missing end_group"
                _ -> fail "missing message"
            _ -> fail "missing field tag"
        _ -> return v

-- | Parses a value encoded in the tag-delimited (\"group\") wire format,
-- whose fields are terminated by an END_GROUP tag for the given field number.
--
-- This is the encoding of message fields with the Protobuf Editions feature
-- @message_encoding = DELIMITED@.  Unlike legacy proto2 groups, the message
-- type of such a field may be shared with other fields (including
-- length-prefixed ones), so its own 'parseMessage' does not know about the
-- terminating tag.
--
-- The input should be positioned just after the START_GROUP tag.  This
-- function scans ahead (skipping nested groups) to find the matching
-- END_GROUP tag, runs the given parser isolated to the bytes before it,
-- and then consumes the END_GROUP tag.
--
-- Fails if the given parser doesn't consume all of the bytes before the
-- END_GROUP tag, or if the parser's recursion depth limit is exceeded.
parseDelimited :: Tag -> Parser a -> Parser a
parseDelimited tag p = do
    remDepth <- remainingRecursionDepth
    if remDepth <= 0
        then fail "parseDelimited: message recursion limit exceeded"
        else do
            len <- lookAhead $ do
                start <- bytesRemaining
                end <- skipGroupFields (remDepth - 1) tag
                return $! start - end
            x <- isolate len $ do
                r <- p
                end <- atEnd
                if end
                    then return r
                    else fail "parseDelimited: parser did not consume the whole group"
            -- Consume the END_GROUP tag, which was already validated above
            -- (and skipped inside 'lookAhead', which rewound the input).
            _ <- getVarInt
            return x

-- | Skips over the fields of a group with the given tag, including its
-- END_GROUP tag.  Returns the number of bytes that remained just before
-- the END_GROUP tag.
--
-- The first argument is the number of further levels of nested groups
-- allowed.
skipGroupFields :: Int -> Tag -> Parser Int
skipGroupFields !remDepth tag = loop
  where
    loop = do
        remaining <- bytesRemaining
        (tag', w) <- splitTypeAndTag <$> getVarInt
        case w of
            0 -> getVarInt >> loop
            1 -> skipBytes 8 >> loop
            2 -> getVarInt >>= skipBytes . fromIntegral >> loop
            3 | remDepth <= 0 ->
                  fail "skipGroupFields: group recursion limit exceeded"
              | otherwise -> skipGroupFields (remDepth - 1) tag' >> loop
            4 | tag' == tag -> return remaining
              | otherwise -> fail $ "Mismatched group-end tag number "
                                    ++ show (unTag tag') ++ ", expected "
                                    ++ show (unTag tag)
            5 -> skipBytes 4 >> loop
            _ -> fail $ "Unknown wire type " ++ show w

splitTypeAndTag :: Word64 -> (Tag, Word8)
splitTypeAndTag w = (fromIntegral $ w `shiftR` 3, fromIntegral (w .&. 7))

joinTypeAndTag :: Tag -> Word8 -> Word64
joinTypeAndTag (Tag t) w = fromIntegral t `shiftL` 3 .|. fromIntegral w

parseFieldSet :: Parser FieldSet
parseFieldSet = loop []
  where
    loop ws = do
        end <- atEnd
        if end
            then return $! reverse ws
            else do
                !w <- parseTaggedValue
                loop (w:ws)

buildFieldSet :: FieldSet -> Builder
buildFieldSet = mconcat . map buildTaggedValue 

buildMessageSet :: FieldSet -> Builder
buildMessageSet = mconcat . map buildTaggedValueAsMessageSet
